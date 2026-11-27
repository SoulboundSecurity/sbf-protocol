// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.19;

/**
 * @title IERC20Send — Minimal send-only interface (no transferFrom)
 */
interface IERC20Send {
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

/**
 * @title ClaimPool
 * @notice Processes anonymous OTU redemptions across multiple tokens
 * @dev Role model (docs/PROTOCOL_SPEC.md sections 5 and 7): the controller
 *      administers roles and the gas fund recipient whitelist and can never
 *      move funds; the operator executes redemptions and nothing else; the gas
 *      manager sends the gas fund to controller-approved recipients and tops
 *      it up with ETH. This contract never executes a call on the gas
 *      manager's behalf, so that role cannot reach the redemption balance.
 *      All role changes carry appointment semantics — administrative authority
 *      never travels with the role it administers.
 * @custom:security-contact security@soulboundsecurity.io
 */
contract ClaimPool {
    // ─── Access Control ────────────────────────────────────────────────

    address public operator;           // Backend operator (processes redemptions)
    address public depositPool;        // Only source of inbound funds
    address public gasManager;         // Sends the gas fund to approved recipients; tops it up with ETH
    address public controller;         // Role administration
    address public pendingController;  // Nominated by the controller; holds nothing until it accepts
    address public constant ETH = address(0);

    // ─── Per-Token Balances ────────────────────────────────────────────

    mapping(address => uint256) public redemptionBalance;  // token => available for redemptions
    mapping(address => uint256) public gasFundBalance;     // token => gas fund reserve

    // ─── Statistics ────────────────────────────────────────────────────

    uint256 public totalRedemptions;
    mapping(address => uint256) public totalRedeemed;       // token => total redeemed
    mapping(address => uint256) public totalGasFeesCollected;

    // Security
    uint256 public maxBatchSize;
    mapping(bytes32 => bool) public processedRedemptions;   // Double-spend prevention
    mapping(address => bool) public approvedTargets;       // Controller-approved recipients of the gas fund

    // ─── Events ────────────────────────────────────────────────────────

    event FundsReceived(address indexed token, uint256 otuAmount, uint256 gasFee);
    event Redeemed(
        address indexed recipient,
        address indexed token,
        uint256 amount,
        bytes32 indexed redemptionHash,
        uint256 timestamp
    );
    event BatchRedeemed(address indexed token, uint256 count, uint256 totalAmount);
    event GasFundUsed(address indexed token, address indexed target, uint256 amount, string purpose);
    event GasFundDeposited(address indexed from, uint256 amount);
    event OperatorChanged(address indexed oldOperator, address indexed newOperator);
    event GasManagerChanged(address indexed oldManager, address indexed newManager);
    event DepositPoolSet(address indexed depositPool);
    event TargetWhitelisted(address indexed target, bool approved);
    event ControllerTransferred(address indexed oldController, address indexed newController);

    // ─── Errors ────────────────────────────────────────────────────────

    error UnauthorizedAccess();
    error InvalidAmount();
    error InsufficientBalance();
    error TransferFailed();
    error AlreadyRedeemed();
    error InvalidAddress();
    error InvalidArrayLength();
    error AlreadyConfigured();
    error TargetNotWhitelisted();

    // ─── Modifiers ─────────────────────────────────────────────────────

    modifier onlyOperator() {
        if (msg.sender != operator) revert UnauthorizedAccess();
        _;
    }

    modifier onlyDepositPool() {
        if (msg.sender != depositPool) revert UnauthorizedAccess();
        _;
    }

    modifier onlyGasManager() {
        if (msg.sender != gasManager) revert UnauthorizedAccess();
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

    // ─── Constructor ───────────────────────────────────────────────────

    /**
     * @dev The deploying address (the SoulBoundDeployer contract in an atomic
     *      system deploy) holds both operator and controller during wiring;
     *      both are handed off before deploySystem returns. See
     *      docs/PROTOCOL_SPEC.md section 6.
     */
    constructor() {
        operator = msg.sender;
        controller = msg.sender;
        maxBatchSize = 50;
        emit OperatorChanged(address(0), msg.sender);
        emit ControllerTransferred(address(0), msg.sender);
    }

    // ─── Fund Reception (from DepositPool only) ────────────────────────

    /**
     * @notice Receive ERC-20 funds from DepositPool with accounting breakdown
     * @param token ERC-20 token address
     * @param otuAmount Amount reserved for OTU redemptions
     * @param gasFee Amount reserved for gas fund
     */
    function receiveFunds(address token, uint256 otuAmount, uint256 gasFee) external onlyDepositPool {
        redemptionBalance[token] += otuAmount;
        gasFundBalance[token] += gasFee;
        totalGasFeesCollected[token] += gasFee;

        emit FundsReceived(token, otuAmount, gasFee);
    }

    /**
     * @notice Receive native ETH from DepositPool
     */
    function receiveFundsETH(uint256 otuAmount, uint256 gasFee) external payable onlyDepositPool {
        if (msg.value != otuAmount + gasFee) revert InvalidAmount();

        redemptionBalance[ETH] += otuAmount;
        gasFundBalance[ETH] += gasFee;
        totalGasFeesCollected[ETH] += gasFee;

        emit FundsReceived(ETH, otuAmount, gasFee);
    }

    // ─── Redemptions ───────────────────────────────────────────────────

    /**
     * @notice Process single OTU redemption
     * @param recipient Address to receive funds; not kept in contract state, permanent in the Redeemed event
     * @param token Token to redeem
     * @param amount Amount to transfer
     * @param redemptionHash Hash of OTU code (idempotency/double-spend prevention)
     */
    function processRedemption(
        address recipient,
        address token,
        uint256 amount,
        bytes32 redemptionHash
    ) external onlyOperator validAddress(recipient) {
        if (amount == 0) revert InvalidAmount();
        // A pool is not a recipient: funds paid to either pool are credited to nobody and cannot be recovered
        if (recipient == address(this) || recipient == depositPool) revert InvalidAddress();
        if (redemptionBalance[token] < amount) revert InsufficientBalance();
        if (processedRedemptions[redemptionHash]) revert AlreadyRedeemed();

        // CEI pattern
        processedRedemptions[redemptionHash] = true;
        totalRedeemed[token] += amount;
        unchecked { ++totalRedemptions; }
        redemptionBalance[token] -= amount;

        _transfer(token, recipient, amount);

        emit Redeemed(recipient, token, amount, redemptionHash, block.timestamp);
    }

    /**
     * @notice Process batch redemptions for timing obfuscation
     * @param recipients Array of recipient addresses
     * @param token Token to redeem (single token per batch for gas efficiency)
     * @param amounts Array of amounts
     * @param redemptionHashes Array of redemption hashes
     */
    function batchProcessRedemptions(
        address[] calldata recipients,
        address token,
        uint256[] calldata amounts,
        bytes32[] calldata redemptionHashes
    ) external onlyOperator {
        uint256 length = recipients.length;
        if (length == 0 || length > maxBatchSize) revert InvalidArrayLength();
        if (length != amounts.length || length != redemptionHashes.length) revert InvalidArrayLength();

        uint256 totalAmount = 0;
        uint256 processedCount = 0;

        // A batch never reverts for one bad item. An item is skipped, and its hash left unused, when the
        // hash is already processed, the amount is zero, the recipient is the zero address or a pool, or
        // the payout itself is refused (a recipient that rejects ETH, a token that blocks the recipient).
        // The batch as a whole is still held to the redemption balance: pre-calculate the total with the
        // first three filters. A hash repeated inside one batch, or an item later refused, is counted
        // here and not paid below, so this can overstate and revert: it fails closed.
        for (uint256 i = 0; i < length;) {
            if (!processedRedemptions[redemptionHashes[i]] && amounts[i] > 0 && _payable(recipients[i])) {
                totalAmount += amounts[i];
            }
            unchecked { ++i; }
        }
        if (redemptionBalance[token] < totalAmount) revert InsufficientBalance();

        // Process
        uint256 actualTotal = 0;
        for (uint256 i = 0; i < length;) {
            if (processedRedemptions[redemptionHashes[i]] || amounts[i] == 0 || !_payable(recipients[i])) {
                unchecked { ++i; }
                continue;
            }

            // Settle before the payout, and undo exactly that if the payout is refused
            processedRedemptions[redemptionHashes[i]] = true;
            redemptionBalance[token] -= amounts[i];

            if (!_send(token, recipients[i], amounts[i])) {
                processedRedemptions[redemptionHashes[i]] = false;
                redemptionBalance[token] += amounts[i];
                unchecked { ++i; }
                continue;
            }

            actualTotal += amounts[i];
            unchecked {
                ++totalRedemptions;
                ++processedCount;
            }

            emit Redeemed(recipients[i], token, amounts[i], redemptionHashes[i], block.timestamp);
            unchecked { ++i; }
        }

        totalRedeemed[token] += actualTotal;
        emit BatchRedeemed(token, processedCount, actualTotal);
    }

    // ─── Gas Fund Operations ───────────────────────────────────────────

    /**
     * @notice Deposit ETH into the gas fund
     * @dev How the gas fund is topped up: with ETH bought with the rake, or
     *      with ETH the deployment supplies itself. A deployment that takes
     *      no rake funds its operations this way alone.
     */
    function depositGasFundETH() external payable onlyGasManager {
        if (msg.value == 0) revert InvalidAmount();

        gasFundBalance[ETH] += msg.value;

        emit GasFundDeposited(msg.sender, msg.value);
    }

    /**
     * @notice Send part of the gas fund to a controller-approved recipient
     * @dev A plain transfer, bounded by the gas fund's balance of `token`.
     *      This contract executes nothing on the gas manager's behalf: no
     *      call data, no allowance. Whatever is done with the funds (a swap
     *      to ETH, paying the operator's gas, subsidising a member's) is
     *      done by the recipient, from its own address. That is what keeps
     *      this role's reach to the gas fund and nothing else.
     * @param token Token to send from the gas fund (ETH = address(0))
     * @param amount Amount to send
     * @param target Recipient; must be on the controller's whitelist
     * @param purpose Description for the audit trail
     */
    function useGasFund(
        address token,
        uint256 amount,
        address target,
        string calldata purpose
    ) external onlyGasManager validAddress(target) {
        if (amount == 0) revert InvalidAmount();
        if (!approvedTargets[target]) revert TargetNotWhitelisted();
        if (gasFundBalance[token] < amount) revert InsufficientBalance();

        gasFundBalance[token] -= amount;

        _transfer(token, target, amount);

        emit GasFundUsed(token, target, amount, purpose);
    }

    // ─── Internal ──────────────────────────────────────────────────────

    /// @dev A redemption may be paid to any address except the zero address and the two pools.
    function _payable(address recipient) internal view returns (bool) {
        return recipient != address(0) && recipient != address(this) && recipient != depositPool;
    }

    /**
     * @dev Shared send path for ETH (low-level call) and ERC-20 (transfer).
     *      Reports a refusal instead of reverting: a recipient that rejects
     *      ETH, or a token that reverts or returns false. The batch path
     *      skips on false; every other path goes through _transfer.
     */
    function _send(address token, address to, uint256 amount) internal returns (bool success) {
        if (token == ETH) {
            (success,) = to.call{value: amount}("");
        } else {
            try IERC20Send(token).transfer(to, amount) returns (bool sent) {
                success = sent;
            } catch {}
        }
    }

    /// @dev _send, reverting TransferFailed on a refusal.
    function _transfer(address token, address to, uint256 amount) internal {
        if (!_send(token, to, amount)) revert TransferFailed();
    }

    // ─── Admin ─────────────────────────────────────────────────────────

    /**
     * @notice One-time wiring of the DepositPool address
     * @dev Set during atomic system deploy (docs/PROTOCOL_SPEC.md section 6);
     *      reverts AlreadyConfigured on any later call.
     * @param _depositPool DepositPool contract address
     */
    function setDepositPool(address _depositPool) external onlyController validAddress(_depositPool) {
        if (depositPool != address(0)) revert AlreadyConfigured();
        depositPool = _depositPool;
        emit DepositPoolSet(_depositPool);
    }

    /**
     * @notice Appoint the gas manager
     * @dev Controller-only appointment; the gas manager spends only against the
     *      approved-target whitelist. See docs/PROTOCOL_SPEC.md section 7.
     * @param _gasManager New gas manager address
     */
    function setGasManager(address _gasManager) external onlyController validAddress(_gasManager) {
        address old = gasManager;
        gasManager = _gasManager;
        emit GasManagerChanged(old, _gasManager);
    }

    /**
     * @notice Appoint the operator
     * @dev Controller-only, single-step by design: the operator key is loaded
     *      once into stateless signing infrastructure and never signs from a
     *      general-purpose wallet, so no acceptance transaction exists. A
     *      rotation to a wrong address is recoverable by rotating again.
     *      Rationale: docs/PROTOCOL_SPEC.md section 5, Access Control.
     * @param newOperator New operator address
     */
    function changeOperator(address newOperator) external onlyController validAddress(newOperator) {
        address old = operator;
        operator = newOperator;
        emit OperatorChanged(old, newOperator);
    }

    /**
     * @notice Nominate a new controller. The role moves when the nominee
     *         calls acceptController, and not before; a later nomination
     *         replaces an earlier one.
     * @dev The controller administers roles and the target whitelist and can
     *      never move funds. Multisig custody expected; see
     *      docs/PROTOCOL_SPEC.md section 7.
     * @param newController New controller address
     */
    function transferController(address newController) external onlyController validAddress(newController) {
        pendingController = newController;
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

    /**
     * @notice Approve or revoke a recipient of the gas fund
     * @dev Controller-curated whitelist consumed by useGasFund; bounds where
     *      gas fund value can exit. See docs/PROTOCOL_SPEC.md section 5.
     * @param target Address to approve or revoke
     * @param approved True to approve, false to revoke
     */
    function setApprovedTarget(address target, bool approved) external onlyController {
        if (target == address(0)) revert InvalidAddress();
        approvedTargets[target] = approved;
        emit TargetWhitelisted(target, approved);
    }

    // ─── View Functions ────────────────────────────────────────────────

    /**
     * @notice Pool accounting for a token: live balance, redemption balance,
     *         gas fund balance, and cumulative gas fees collected
     * @param token Token address (address(0) for ETH)
     */
    function getPoolStats(address token) external view returns (
        uint256 totalBalance,
        uint256 redemptionBal,
        uint256 gasFundBal,
        uint256 gasFeesCollected
    ) {
        uint256 balance = token == ETH
            ? address(this).balance
            : IERC20Send(token).balanceOf(address(this));
        return (balance, redemptionBalance[token], gasFundBalance[token], totalGasFeesCollected[token]);
    }

    /**
     * @notice Whether a redemption hash has already been processed
     * @dev The double-spend guard consumed by processRedemption (revert) and
     *      batchProcessRedemptions (silent skip). See docs/PROTOCOL_SPEC.md
     *      section 5.
     * @param redemptionHash keccak256 redemption identifier
     */
    function isRedeemed(bytes32 redemptionHash) external view returns (bool) {
        return processedRedemptions[redemptionHash];
    }

    /**
     * @dev Accepts ETH from the gas manager only (swap proceeds and top-ups),
     *      credited to the ETH gas fund. The DepositPool funds this contract
     *      through receiveFundsETH, never by a plain send. All other senders
     *      revert.
     */
    receive() external payable {
        if (msg.sender != gasManager) revert UnauthorizedAccess();
        gasFundBalance[ETH] += msg.value;
        emit GasFundDeposited(msg.sender, msg.value);
    }
}
