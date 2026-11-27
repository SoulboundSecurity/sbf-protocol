// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.19;

import "./interfaces/ISoulBoundToken.sol";

/**
 * @title IERC20 — Minimal interface for token interactions
 */
interface IERC20 {
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

/**
 * @title IClaimPool — Interface for fund reception
 */
interface IClaimPool {
    function receiveFunds(address token, uint256 otuAmount, uint256 gasFee) external;
    function receiveFundsETH(uint256 otuAmount, uint256 gasFee) external payable;
}

/**
 * @title DepositPool
 * @notice Manages multi-token deposits and OTU generation with per-transaction fee attestation
 * @dev SBT-gated access. Fee tier is per-transaction via EIP-712 signed attestation, NOT per-user.
 *      Same user can do charitable OTUs and commercial OTUs from the same account.
 *
 *      Fee flow on generateOTU:
 *        1. Protocol fee → protocolTreasury (direct transfer)
 *        2. OTU amount + gas fee → ClaimPool (via receiveFunds/receiveFundsETH)
 *
 *      Fee structure (on top of OTU amount):
 *        Charitable: 1.00% protocol, plus the deployment's gas fee
 *        Commercial: 2.00% protocol, plus the deployment's gas fee (off at deployment)
 *        The gas fee is set at deployment and fixed after; zero is allowed.
 *
 * @custom:security-contact security@soulboundsecurity.io
 */
contract DepositPool {
    // ─── Types ─────────────────────────────────────────────────────────

    enum FeeTier { CHARITABLE, COMMERCIAL }

    // EIP-712 domain separator components
    bytes32 private immutable DOMAIN_SEPARATOR;
    uint256 private immutable DOMAIN_CHAIN_ID;
    string private _domainName;                   // What a member's wallet shows as the signing domain; set at deployment
    bytes32 private constant DOMAIN_TYPEHASH = keccak256(
        "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"
    );
    bytes32 private constant ATTESTATION_TYPEHASH = keccak256(
        "OTUAttestation(address depositor,address token,uint256 amount,uint8 feeTier,uint256 nonce,string purpose)"
    );

    // Purpose strings — show in MetaMask signing prompt via EIP-712 typed data
    string private constant CHARITABLE_PURPOSE =
        "I attest this transfer is for charitable, donation, or personal gift purposes";
    string private constant COMMERCIAL_PURPOSE =
        "I attest this transfer is for commercial or business purposes";
    bytes32 private constant CHARITABLE_PURPOSE_HASH = keccak256(bytes(CHARITABLE_PURPOSE));
    bytes32 private constant COMMERCIAL_PURPOSE_HASH = keccak256(bytes(COMMERCIAL_PURPOSE));

    // ─── Immutables & Config ───────────────────────────────────────────

    ISoulBoundToken public immutable sbtContract;
    address public controller;                    // Multisig for governance
    address public pendingController;             // Nominated by the controller; holds nothing until it accepts

    // Token whitelist
    mapping(address => bool) public supportedTokens;
    address[] public tokenList;
    mapping(address => bool) private _everListed;  // Keeps a relisted token from entering tokenList twice
    address public constant ETH = address(0);     // Sentinel for native ETH

    // Fee configuration (basis points)
    uint256 public immutable GAS_FEE_BPS;         // Set at deployment, fixed after; zero is allowed
    uint256 public constant MAX_GAS_FEE_BPS = 500; // The most a deployment may set: 5%, as for the protocol fee
    uint256 public constant BPS_DENOMINATOR = 10000;

    // Per-tier protocol fee (modifiable by controller, capped at 5%)
    uint256 public charitableFeeBps = 100;         // 1.00%
    uint256 public commercialFeeBps = 200;         // 2.00%
    bool public commercialEnabled = false;          // Off at deployment; the controller turns it on (toggleCommercial)

    // ─── State ─────────────────────────────────────────────────────────

    mapping(address => mapping(address => uint256)) private _balances; // user => token => balance
    mapping(address => uint256) public totalDeposited;                 // token => total
    uint256 public totalOTUsGenerated;

    address public claimPool;
    address public protocolTreasury;

    // ─── Events ────────────────────────────────────────────────────────

    event Deposited(address indexed user, address indexed token, uint256 amount, uint256 newBalance);
    event DepositedETH(address indexed user, uint256 amount, uint256 newBalance);
    event OTUGenerated(
        address indexed user,
        address indexed token,
        uint256 amount,
        uint256 protocolFee,
        uint256 gasFee,
        FeeTier tier,
        uint256 nonce
    );
    event ClaimPoolSet(address indexed claimPool);
    event ProtocolTreasurySet(address indexed treasury);
    event EmergencyWithdrawal(address indexed user, address indexed token, uint256 amount);
    event TokenAdded(address indexed token);
    event TokenRemoved(address indexed token);
    event CommercialToggled(bool enabled);
    event FeesUpdated(uint256 charitableBps, uint256 commercialBps);
    event ControllerTransferred(address indexed oldController, address indexed newController);

    // ─── Errors ────────────────────────────────────────────────────────

    error UnauthorizedAccess();
    error InsufficientBalance();
    error InvalidAmount();
    error TransferFailed();
    error ContractNotConfigured();
    error AlreadyConfigured();
    error InvalidAddress();
    error UnsupportedToken();
    error CommercialDisabled();
    error InvalidAttestation();
    error FeeTooHigh();
    error TotalExceedsMax();
    error InvalidDomainName();

    // ─── Modifiers ─────────────────────────────────────────────────────

    modifier onlySBTHolder() {
        if (!sbtContract.hasSBT(msg.sender)) revert UnauthorizedAccess();
        _;
    }

    modifier onlyController() {
        if (msg.sender != controller) revert UnauthorizedAccess();
        _;
    }

    modifier validAddress(address addr) {
        if (addr == address(0)) revert InvalidAddress();
        _;
    }

    modifier configured() {
        if (claimPool == address(0) || protocolTreasury == address(0)) revert ContractNotConfigured();
        _;
    }

    modifier tokenSupported(address token) {
        if (!supportedTokens[token]) revert UnsupportedToken();
        _;
    }

    // ─── Constructor ───────────────────────────────────────────────────

    /**
     * @dev Binds the SBT gate and controller at deploy and freezes the EIP-712
     *      domain separator to this deployment's name, this contract address
     *      and this chain. Native ETH is whitelisted unconditionally. See
     *      docs/PROTOCOL_SPEC.md sections 3 and 4.
     * @param _sbtContract The identity token that gates deposits
     * @param _controller Initial controller (multisig custody expected)
     * @param _gasFeeBps The gas fee for this deployment, in basis points of
     *        each code's face value. Chosen once, for the chain and the
     *        operating model, and fixed from then on. Zero is allowed: a
     *        deployment that takes no gas fee funds its gas fund directly
     *        (ClaimPool.depositGasFundETH). Capped at MAX_GAS_FEE_BPS.
     * @param _name The EIP-712 domain name: what a member's wallet shows as
     *        the party asking for the signature. Each deployment sets its
     *        own, and it is fixed from then on. Empty is refused.
     */
    constructor(address _sbtContract, address _controller, uint256 _gasFeeBps, string memory _name)
        validAddress(_sbtContract)
        validAddress(_controller)
    {
        if (_gasFeeBps > MAX_GAS_FEE_BPS) revert FeeTooHigh();
        if (bytes(_name).length == 0) revert InvalidDomainName();
        sbtContract = ISoulBoundToken(_sbtContract);
        controller = _controller;
        GAS_FEE_BPS = _gasFeeBps;

        // Native ETH always supported
        supportedTokens[ETH] = true;
        _everListed[ETH] = true;
        tokenList.push(ETH);

        // EIP-712 domain separator (immutable, bound to this deployment's name, this contract + chain)
        _domainName = _name;
        DOMAIN_CHAIN_ID = block.chainid;
        DOMAIN_SEPARATOR = keccak256(abi.encode(
            DOMAIN_TYPEHASH,
            keccak256(bytes(_name)),
            keccak256("1"),
            block.chainid,
            address(this)
        ));
    }

    // ─── Token Whitelist ───────────────────────────────────────────────

    /**
     * @notice Whitelist an ERC-20 token for deposits and OTU generation
     * @dev Idempotent: re-adding a supported token is a no-op.
     * @param token ERC-20 token address
     */
    function addToken(address token) external onlyController validAddress(token) {
        if (supportedTokens[token]) return;
        supportedTokens[token] = true;
        if (!_everListed[token]) {
            _everListed[token] = true;
            tokenList.push(token);
        }
        emit TokenAdded(token);
    }

    /**
     * @notice Delist an ERC-20 token from new deposits and OTU generation
     * @dev ETH cannot be delisted. Existing balances in a delisted token remain
     *      fully withdrawable via emergencyWithdraw (unconditional exit).
     * @param token ERC-20 token address
     */
    function removeToken(address token) external onlyController {
        if (token == ETH) revert InvalidAddress();
        if (!supportedTokens[token]) return;
        supportedTokens[token] = false;
        emit TokenRemoved(token);
    }

    // ─── Deposits (No Fees) ────────────────────────────────────────────

    /**
     * @notice Deposit ERC-20 tokens
     * @param token ERC-20 token address (must be whitelisted)
     * @param amount Amount to deposit (requires prior approval)
     */
    function deposit(address token, uint256 amount)
        external
        onlySBTHolder
        tokenSupported(token)
    {
        if (token == ETH) revert InvalidAddress();
        if (amount == 0) revert InvalidAmount();

        bool success = IERC20(token).transferFrom(msg.sender, address(this), amount);
        if (!success) revert TransferFailed();

        _balances[msg.sender][token] += amount;
        totalDeposited[token] += amount;

        emit Deposited(msg.sender, token, amount, _balances[msg.sender][token]);
    }

    /**
     * @notice Deposit native ETH
     */
    function depositETH() external payable onlySBTHolder {
        if (msg.value == 0) revert InvalidAmount();

        _balances[msg.sender][ETH] += msg.value;
        totalDeposited[ETH] += msg.value;

        emit DepositedETH(msg.sender, msg.value, _balances[msg.sender][ETH]);
    }

    // ─── OTU Generation (Per-Transaction Fee Attestation) ──────────────

    /**
     * @notice Generate OTU with per-transaction fee attestation
     * @param token Token address (address(0) for ETH)
     * @param amount OTU face value — fees are charged ON TOP
     * @param tier CHARITABLE or COMMERCIAL (when enabled); the tier's protocol fee and the deployment's gas fee are charged on top
     * @param maxTotal The most the caller agrees to be debited: face value
     *        plus fees. The attestation commits to the tier, not the rate,
     *        so this is how a member bounds a fee change between the quote
     *        and inclusion. Pass the totalRequired that calculateFees
     *        returned when quoting
     * @param attestationSig EIP-712 signature from user attesting to purpose
     */
    function generateOTU(
        address token,
        uint256 amount,
        FeeTier tier,
        uint256 maxTotal,
        bytes calldata attestationSig
    ) external onlySBTHolder configured tokenSupported(token) {
        if (amount == 0) revert InvalidAmount();
        if (tier == FeeTier.COMMERCIAL && !commercialEnabled) revert CommercialDisabled();

        // Get nonce from SBT (prevents attestation replay)
        (, uint256 currentNonce) = sbtContract.getAccountData(msg.sender);

        // Verify EIP-712 attestation
        _verifyAttestation(msg.sender, token, amount, tier, currentNonce, attestationSig);

        // Calculate fees on top
        uint256 protocolFeeBps = tier == FeeTier.CHARITABLE ? charitableFeeBps : commercialFeeBps;
        uint256 protocolFee = (amount * protocolFeeBps) / BPS_DENOMINATOR;
        uint256 gasFee = (amount * GAS_FEE_BPS) / BPS_DENOMINATOR;
        uint256 totalRequired = amount + protocolFee + gasFee;

        if (totalRequired > maxTotal) revert TotalExceedsMax();
        if (_balances[msg.sender][token] < totalRequired) revert InsufficientBalance();

        // CEI: update state before external calls
        _balances[msg.sender][token] -= totalRequired;
        totalDeposited[token] -= totalRequired;
        unchecked { ++totalOTUsGenerated; }

        // Increment SBT nonce (invalidates this attestation sig for replay)
        uint256 newNonce = sbtContract.incrementNonce(msg.sender);

        // Distribute: protocol fee → treasury, OTU + gas → ClaimPool
        if (token == ETH) {
            _distributeETH(amount, protocolFee, gasFee);
        } else {
            _distributeERC20(token, amount, protocolFee, gasFee);
        }

        emit OTUGenerated(msg.sender, token, amount, protocolFee, gasFee, tier, newNonce);

        // NOTE: Actual OTU code generated OFF-CHAIN by backend. Never on-chain.
    }

    // ─── Fee Distribution (Internal) ───────────────────────────────────

    /**
     * @dev ETH fee distribution: protocol fee direct to treasury, then OTU
     *      amount + gas fee to ClaimPool with accounting via receiveFundsETH.
     */
    function _distributeETH(uint256 otuAmount, uint256 protocolFee, uint256 gasFee) internal {
        // 1. Protocol fee → treasury (nothing is sent when the fee is zero)
        if (protocolFee > 0) {
            (bool s1,) = protocolTreasury.call{value: protocolFee}("");
            if (!s1) revert TransferFailed();
        }

        // 2. OTU + gas → ClaimPool (explicit function call with accounting)
        IClaimPool(claimPool).receiveFundsETH{value: otuAmount + gasFee}(otuAmount, gasFee);
    }

    /**
     * @dev ERC-20 fee distribution: protocol fee direct to treasury, token
     *      transfer to ClaimPool, then the receiveFunds accounting call.
     */
    function _distributeERC20(address token, uint256 otuAmount, uint256 protocolFee, uint256 gasFee) internal {
        // 1. Protocol fee → treasury (nothing is sent when the fee is zero)
        if (protocolFee > 0) {
            bool s1 = IERC20(token).transfer(protocolTreasury, protocolFee);
            if (!s1) revert TransferFailed();
        }

        // 2. Tokens → ClaimPool, then accounting call
        uint256 claimAmount = otuAmount + gasFee;
        bool s2 = IERC20(token).transfer(claimPool, claimAmount);
        if (!s2) revert TransferFailed();

        IClaimPool(claimPool).receiveFunds(token, otuAmount, gasFee);
    }

    // ─── EIP-712 Attestation Verification ──────────────────────────────

    /**
     * @dev Verifies the EIP-712 purpose attestation: struct hash over
     *      (depositor, token, amount, tier, SBT nonce, purpose string hash),
     *      domain-bound to this contract and chain. The SBT nonce makes each
     *      signature single-use. Scheme: docs/PROTOCOL_SPEC.md section 4.
     */
    function _verifyAttestation(
        address depositor,
        address token,
        uint256 amount,
        FeeTier tier,
        uint256 nonce,
        bytes calldata sig
    ) internal view {
        bytes32 purposeHash = tier == FeeTier.CHARITABLE
            ? CHARITABLE_PURPOSE_HASH
            : COMMERCIAL_PURPOSE_HASH;

        bytes32 structHash = keccak256(abi.encode(
            ATTESTATION_TYPEHASH,
            depositor,
            token,
            amount,
            uint8(tier),
            nonce,
            purposeHash
        ));

        bytes32 digest = keccak256(abi.encodePacked(
            "\x19\x01",
            DOMAIN_SEPARATOR,
            structHash
        ));

        address recovered = _recoverSigner(digest, sig);
        if (recovered != depositor) revert InvalidAttestation();
    }

    /**
     * @dev ecrecover with malleability hardening: 65-byte signatures only,
     *      EIP-2 low-s enforcement, v restricted to 27/28, zero-address
     *      recovery rejected.
     */
    function _recoverSigner(bytes32 digest, bytes calldata sig) internal pure returns (address) {
        if (sig.length != 65) revert InvalidAttestation();

        bytes32 r;
        bytes32 s;
        uint8 v;

        assembly {
            r := calldataload(sig.offset)
            s := calldataload(add(sig.offset, 32))
            v := byte(0, calldataload(add(sig.offset, 64)))
        }

        // EIP-2: restrict s to lower half order to prevent signature malleability
        if (uint256(s) > 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0) {
            revert InvalidAttestation();
        }
        if (v != 27 && v != 28) revert InvalidAttestation();

        address recovered = ecrecover(digest, v, r, s);
        if (recovered == address(0)) revert InvalidAttestation();
        return recovered;
    }

    // ─── Controller Functions ──────────────────────────────────────────

    /**
     * @notice One-time wiring of the ClaimPool address
     * @dev Set during atomic system deploy (docs/PROTOCOL_SPEC.md section 6);
     *      reverts AlreadyConfigured on any later call.
     * @param _claimPool ClaimPool contract address
     */
    function setClaimPool(address _claimPool) external onlyController validAddress(_claimPool) {
        if (claimPool != address(0)) revert AlreadyConfigured();
        // The same rule as setProtocolTreasury, whichever of the two is set first
        if (_claimPool == address(this) || _claimPool == protocolTreasury) revert InvalidAddress();
        claimPool = _claimPool;
        emit ClaimPoolSet(_claimPool);
    }

    /**
     * @notice Set protocol treasury (can be updated — not one-time)
     */
    function setProtocolTreasury(address _treasury) external onlyController validAddress(_treasury) {
        // A pool is not a treasury: a fee sent to either pool is credited to nobody and cannot be recovered
        if (_treasury == address(this) || _treasury == claimPool) revert InvalidAddress();
        protocolTreasury = _treasury;
        emit ProtocolTreasurySet(_treasury);
    }

    /**
     * @notice Enable or disable the commercial fee tier
     * @dev Disabled at deployment; generateOTU with FeeTier.COMMERCIAL reverts
     *      while disabled. See docs/PROTOCOL_SPEC.md section 3.
     * @param enabled True to enable the commercial tier
     */
    function toggleCommercial(bool enabled) external onlyController {
        commercialEnabled = enabled;
        emit CommercialToggled(enabled);
    }

    /**
     * @notice Update fee rates (capped at 500 bps / 5% each)
     * @dev Gas fee is immutable once deployed
     */
    function updateFees(uint256 _charitableBps, uint256 _commercialBps) external onlyController {
        if (_charitableBps > 500 || _commercialBps > 500) revert FeeTooHigh();
        charitableFeeBps = _charitableBps;
        commercialFeeBps = _commercialBps;
        emit FeesUpdated(_charitableBps, _commercialBps);
    }

    /**
     * @notice Nominate a new controller. The role moves when the nominee
     *         calls acceptController, and not before; a later nomination
     *         replaces an earlier one.
     * @dev Multisig custody expected; see docs/PROTOCOL_SPEC.md section 7.
     * @param _newController New controller address
     */
    function transferController(address _newController) external onlyController validAddress(_newController) {
        pendingController = _newController;
    }

    /**
     * @notice Take the controller role, as the address the controller nominated
     * @dev The handover is complete only here, so a role can never pass to an
     *      address that cannot act.
     */
    function acceptController() external {
        if (msg.sender != pendingController) revert UnauthorizedAccess();
        address old = controller;
        controller = msg.sender;
        pendingController = address(0);
        emit ControllerTransferred(old, msg.sender);
    }

    // ─── Emergency ─────────────────────────────────────────────────────

    /**
     * @notice Emergency withdrawal — returns user's full balance for a token
     * @param token Token to withdraw (address(0) for ETH)
     * @dev No fees. No token whitelist check — must work even if token is delisted.
     */
    function emergencyWithdraw(address token) external onlySBTHolder {
        uint256 amount = _balances[msg.sender][token];
        if (amount == 0) revert InsufficientBalance();

        _balances[msg.sender][token] = 0;
        totalDeposited[token] -= amount;

        if (token == ETH) {
            (bool success,) = msg.sender.call{value: amount}("");
            if (!success) revert TransferFailed();
        } else {
            bool success = IERC20(token).transfer(msg.sender, amount);
            if (!success) revert TransferFailed();
        }

        emit EmergencyWithdrawal(msg.sender, token, amount);
    }

    // ─── View Functions ────────────────────────────────────────────────

    /**
     * @notice A user's internal balance for a token
     * @param user Account address
     * @param token Token address (address(0) for ETH)
     */
    function getBalance(address user, address token) external view returns (uint256) {
        return _balances[user][token];
    }

    /**
     * @notice Calculate fees for a given amount and tier
     * @return protocolFee Protocol fee amount
     * @return gasFee Gas fund fee amount
     * @return totalFees Sum of all fees
     * @return totalRequired OTU amount + all fees (what gets deducted from balance)
     */
    function calculateFees(uint256 amount, FeeTier tier) external view returns (
        uint256 protocolFee,
        uint256 gasFee,
        uint256 totalFees,
        uint256 totalRequired
    ) {
        uint256 protocolBps = tier == FeeTier.CHARITABLE ? charitableFeeBps : commercialFeeBps;
        protocolFee = (amount * protocolBps) / BPS_DENOMINATOR;
        gasFee = (amount * GAS_FEE_BPS) / BPS_DENOMINATOR;
        totalFees = protocolFee + gasFee;
        totalRequired = amount + totalFees;
    }

    /**
     * @notice Preflight check mirroring every generateOTU gate except the
     *         attestation signature
     * @dev For frontends: SBT, configuration, whitelist, tier, and balance
     *      checks in one call, without a revert path.
     */
    function canGenerateOTU(address user, address token, uint256 amount, FeeTier tier) external view returns (bool) {
        if (!sbtContract.hasSBT(user) || amount == 0) return false;
        if (claimPool == address(0) || protocolTreasury == address(0)) return false;
        if (!supportedTokens[token]) return false;
        if (tier == FeeTier.COMMERCIAL && !commercialEnabled) return false;

        // Each fee rounds down on its own, exactly as generateOTU charges them
        uint256 protocolBps = tier == FeeTier.CHARITABLE ? charitableFeeBps : commercialFeeBps;
        uint256 protocolFee = (amount * protocolBps) / BPS_DENOMINATOR;
        uint256 gasFee = (amount * GAS_FEE_BPS) / BPS_DENOMINATOR;
        return _balances[user][token] >= amount + protocolFee + gasFee;
    }

    /**
     * @notice Wiring status: whether ClaimPool and treasury are set, and where
     */
    function getConfiguration() external view returns (
        bool ready,
        address claimPoolAddr,
        address treasuryAddr
    ) {
        return (
            claimPool != address(0) && protocolTreasury != address(0),
            claimPool,
            protocolTreasury
        );
    }

    /**
     * @notice Pool accounting for a token: tracked deposits, OTUs generated,
     *         and the contract's live balance
     * @param token Token address (address(0) for ETH)
     */
    function getPoolStats(address token) external view returns (
        uint256 totalDeposits,
        uint256 totalOTUs,
        uint256 poolBalance
    ) {
        uint256 balance = token == ETH
            ? address(this).balance
            : IERC20(token).balanceOf(address(this));
        return (totalDeposited[token], totalOTUsGenerated, balance);
    }

    /**
     * @notice Whether ClaimPool and treasury wiring is complete
     */
    function isConfigured() external view returns (bool) {
        return claimPool != address(0) && protocolTreasury != address(0);
    }

    /**
     * @notice Every token ever whitelisted, including since-delisted entries
     * @dev Check supportedTokens for current status; delisted tokens remain in
     *      this list by design.
     */
    function getTokenList() external view returns (address[] memory) {
        return tokenList;
    }

    /**
     * @notice Get EIP-712 domain separator for frontend signature construction
     */
    function getDomainSeparator() external view returns (bytes32) {
        return DOMAIN_SEPARATOR;
    }

    /**
     * @notice The EIP-712 domain a member signs under, as EIP-5267 defines it
     * @dev The name is this deployment's own. The chain id is the one the
     *      separator was fixed to at construction.
     */
    function eip712Domain() external view returns (
        bytes1 fields,
        string memory name,
        string memory version,
        uint256 chainId,
        address verifyingContract,
        bytes32 salt,
        uint256[] memory extensions
    ) {
        return (hex"0f", _domainName, "1", DOMAIN_CHAIN_ID, address(this), bytes32(0), new uint256[](0));
    }

    /**
     * @notice Get attestation type hash for frontend signature construction
     */
    function getAttestationTypehash() external pure returns (bytes32) {
        return ATTESTATION_TYPEHASH;
    }
}
