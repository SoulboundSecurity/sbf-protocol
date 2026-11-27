// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.19;

import "./interfaces/ISoulBoundToken.sol";

/**
 * @title SoulBoundToken
 * @notice Non-transferable token representing persistent user identity
 * @dev One SBT per address, derived canonically from msg.sender at mint:
 *      identity cannot be minted on behalf of another address and soulboundIds
 *      cannot collide or be chosen. See docs/PROTOCOL_SPEC.md section 2.
 * @custom:security-contact security@soulboundsecurity.io
 */
contract SoulBoundToken is ISoulBoundToken {
    /// @dev Namespaces soulboundId derivation per deployment. Set at
    ///      construction, fixed from then on, never zero.
    bytes32 private immutable ACCOUNT_ID_SALT;

    struct SBTData {
        bytes32 soulboundId;         // Canonically derived identifier: a public hash of the address, a salt and the chain id
        bytes32 zkpCommitment;       // Privado ID ZKP commitment hash
        uint256 nonce;               // OTU generation counter (prevents replay)
        uint256 mintedAt;            // Creation timestamp
        bytes32 eulaHash;            // Hash of the EULA the member last accepted: at mint, or since
        bool exists;                 // Existence flag
    }

    // State variables
    mapping(address => SBTData) private _sbtRegistry;
    uint256 private _totalSBTs;
    address public depositPoolContract;

    // Current EULA — must match at mint time
    bytes32 public currentEulaHash;
    address public controller;
    address public pendingController;  // Nominated by the controller; holds nothing until it accepts

    // Events
    event SBTMinted(
        address indexed owner,
        bytes32 indexed soulboundId,
        bytes32 zkpCommitment,
        bytes32 eulaHash,
        uint256 timestamp
    );
    event NonceIncremented(address indexed owner, uint256 newNonce);
    event DepositPoolSet(address indexed depositPool);
    event EulaUpdated(bytes32 indexed oldHash, bytes32 indexed newHash);
    event EulaAccepted(address indexed owner, bytes32 indexed eulaHash);
    event ZKPCommitmentUpdated(address indexed owner, bytes32 newCommitment);
    event ControllerTransferred(address indexed oldController, address indexed newController);

    // Errors
    error SBTAlreadyExists();
    error InvalidSalt();
    error SBTNotFound();
    error UnauthorizedAccess();
    error DepositPoolAlreadySet();
    error InvalidAddress();
    error EulaMismatch();
    error EulaNotSet();

    // Modifiers
    modifier onlyDepositPool() {
        if (msg.sender != depositPoolContract) revert UnauthorizedAccess();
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

    /**
     * @dev Controller is the SoulBoundDeployer contract during an atomic system
     *      deploy, handed off before deploySystem returns.
     * @param _controller Initial controller address
     * @param _salt Namespaces this deployment's identifiers: the deployer's
     *        own choice, any 32-byte value unique to the deployment. Zero is
     *        refused.
     */
    constructor(address _controller, bytes32 _salt) validAddress(_controller) {
        if (_salt == bytes32(0)) revert InvalidSalt();
        controller = _controller;
        ACCOUNT_ID_SALT = _salt;
    }

    // ─── EULA Management ───────────────────────────────────────────────

    /**
     * @notice Set or update the required EULA hash
     * @param _eulaHash keccak256 hash of the current EULA document
     */
    function setEulaHash(bytes32 _eulaHash) external onlyController {
        if (_eulaHash == bytes32(0)) revert EulaMismatch();
        bytes32 oldHash = currentEulaHash;
        currentEulaHash = _eulaHash;
        emit EulaUpdated(oldHash, _eulaHash);
    }

    // ─── Minting ───────────────────────────────────────────────────────

    /**
     * @notice Mint SBT with EULA acceptance gate. soulboundId is derived canonically from msg.sender.
     * @param _zkpCommitment Privado ID ZKP commitment (can be bytes32(0) if not yet verified)
     * @param _eulaHash Must match currentEulaHash — the transaction signature IS the acceptance
     */
    function mintSBT(
        bytes32 _zkpCommitment,
        bytes32 _eulaHash
    ) external {
        if (_sbtRegistry[msg.sender].exists) revert SBTAlreadyExists();
        if (currentEulaHash == bytes32(0)) revert EulaNotSet();
        if (_eulaHash != currentEulaHash) revert EulaMismatch();

        bytes32 derivedSoulboundId = keccak256(
            abi.encodePacked(msg.sender, ACCOUNT_ID_SALT, block.chainid)
        );

        _sbtRegistry[msg.sender] = SBTData({
            soulboundId: derivedSoulboundId,
            zkpCommitment: _zkpCommitment,
            nonce: 0,
            mintedAt: block.timestamp,
            eulaHash: _eulaHash,
            exists: true
        });

        unchecked { ++_totalSBTs; }

        emit SBTMinted(msg.sender, derivedSoulboundId, _zkpCommitment, _eulaHash, block.timestamp);
    }

    /**
     * @notice Accept the current terms, as an existing member
     * @dev Records the acceptance and gates nothing. Whether a member who
     *      joined under earlier terms must accept the current ones before
     *      being served is the deployment's policy, applied off chain.
     * @param _eulaHash Must match currentEulaHash: the member states which
     *        terms they are accepting
     */
    function acceptEula(bytes32 _eulaHash) external {
        if (!_sbtRegistry[msg.sender].exists) revert SBTNotFound();
        if (_eulaHash != currentEulaHash) revert EulaMismatch();

        _sbtRegistry[msg.sender].eulaHash = _eulaHash;
        emit EulaAccepted(msg.sender, _eulaHash);
    }

    // ─── ZKP Commitment ────────────────────────────────────────────────

    /**
     * @notice Set, replace or clear the caller's ZKP commitment
     * @param _zkpCommitment New ZKP commitment hash; bytes32(0) clears it,
     *        which returns the record to what mint allows
     */
    function updateZKPCommitment(bytes32 _zkpCommitment) external {
        if (!_sbtRegistry[msg.sender].exists) revert SBTNotFound();

        _sbtRegistry[msg.sender].zkpCommitment = _zkpCommitment;
        emit ZKPCommitmentUpdated(msg.sender, _zkpCommitment);
    }

    // ─── Soulbound ID Generation ───────────────────────────────────────

    /**
     * @notice Generate canonical soulboundId for an address (matches mintSBT derivation)
     * @param account Address to generate ID for
     * @return bytes32 Deterministic hash of the address, the salt and the chain id; public, not a secret
     */
    function generateSoulboundId(address account) external view validAddress(account) returns (bytes32) {
        return keccak256(abi.encodePacked(account, ACCOUNT_ID_SALT, block.chainid));
    }

    // ─── ISoulBoundToken Implementation ────────────────────────────────

    /// @inheritdoc ISoulBoundToken
    function hasSBT(address account) external view override returns (bool) {
        return _sbtRegistry[account].exists;
    }

    /// @inheritdoc ISoulBoundToken
    function getAccountData(address account) external view override returns (bytes32, uint256) {
        if (!_sbtRegistry[account].exists) revert SBTNotFound();
        SBTData storage data = _sbtRegistry[account];
        return (data.soulboundId, data.nonce);
    }

    /// @inheritdoc ISoulBoundToken
    function incrementNonce(address account) external override onlyDepositPool returns (uint256) {
        if (!_sbtRegistry[account].exists) revert SBTNotFound();
        unchecked { ++_sbtRegistry[account].nonce; }
        uint256 newNonce = _sbtRegistry[account].nonce;
        emit NonceIncremented(account, newNonce);
        return newNonce;
    }

    /// @inheritdoc ISoulBoundToken
    function totalSBTs() external view override returns (uint256) {
        return _totalSBTs;
    }

    // ─── Configuration ─────────────────────────────────────────────────

    /**
     * @notice Set deposit pool contract address (one-time only)
     * @param _depositPool Address of the deposit pool contract
     */
    function setDepositPool(address _depositPool) external onlyController validAddress(_depositPool) {
        if (depositPoolContract != address(0)) revert DepositPoolAlreadySet();
        depositPoolContract = _depositPool;
        emit DepositPoolSet(_depositPool);
    }

    /**
     * @notice Nominate a new controller. The role moves when the nominee
     *         calls acceptController, and not before; a later nomination
     *         replaces an earlier one.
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

    // ─── View Functions ────────────────────────────────────────────────

    /**
     * @notice Get complete SBT data for an account
     */
    function getSBTData(address account) external view returns (
        bytes32 soulboundId,
        bytes32 zkpCommitment,
        uint256 nonce,
        uint256 mintedAt,
        bytes32 eulaHash,
        bool exists
    ) {
        SBTData storage data = _sbtRegistry[account];
        return (data.soulboundId, data.zkpCommitment, data.nonce, data.mintedAt, data.eulaHash, data.exists);
    }

    /**
     * @notice Whether the DepositPool link has been wired
     */
    function isInitialized() external view returns (bool) {
        return depositPoolContract != address(0);
    }
}
