// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.19;

import "./SoulBoundToken.sol";
import "./DepositPool.sol";
import "./ClaimPool.sol";

/**
 * @title SoulBoundDeployer
 * @notice Atomic deployment and configuration of complete SoulBound Finance system
 * @dev Deploys all contracts, links them, configures tokens, and hands off roles
 *      in a single transaction. Controller role on all three contracts goes to
 *      msg.sender; the ClaimPool operator is set directly from the _operator
 *      parameter. Sequence and recommended ceremony: docs/PROTOCOL_SPEC.md
 *      section 6.
 * @custom:security-contact security@soulboundsecurity.io
 */
contract SoulBoundDeployer {
    // Deployment state
    address public sbtContract;
    address public depositPool;
    address payable public claimPool;
    address public protocolTreasury;
    address public gasManager;

    // Metadata
    uint256 public deployedAt;
    string public constant VERSION = "1.1.0";
    uint256 public immutable chainId;

    // Events
    event SystemDeployed(
        address indexed sbt,
        address indexed deposit,
        address indexed claim,
        address protocolTreasury,
        address gasManager,
        uint256 timestamp
    );
    event TokensConfigured(address[] tokens);

    // Errors
    error InvalidAddress();
    error InvalidEulaHash();
    error AlreadyDeployed();

    /**
     * @dev Pins the deployment chain id; deploySystem does the real work.
     */
    constructor() {
        chainId = block.chainid;
    }

    /**
     * @notice Deploy complete SoulBound Finance system atomically
     * @param _protocolTreasury Address to receive protocol fees
     * @param _gasManager Address that sends the gas fund to approved recipients and tops it up
     * @param _operator ClaimPool operator; set directly to its final value and
     *        rotatable by the ClaimPool controller thereafter
     * @param _eulaHash Initial EULA hash for SBT minting gate
     * @param _gasFeeBps Gas fee for this deployment, in basis points of each
     *        code's face value; fixed once deployed, zero allowed, capped by
     *        DepositPool.MAX_GAS_FEE_BPS
     * @param _domainName The EIP-712 domain name members sign under: what
     *        their wallet shows as the party asking. Fixed once deployed;
     *        empty is refused
     * @param _idSalt The deployer's own choice of salt for this deployment's
     *        member identifiers: any 32-byte value unique to the deployment.
     *        Fixed once deployed; zero is refused
     * @param _tokens ERC-20 token addresses to whitelist (ETH is automatic)
     * @return _sbt SoulBoundToken address
     * @return _deposit DepositPool address
     * @return _claim ClaimPool address
     *
     * @dev msg.sender is nominated controller of all three contracts and takes
     *      each role by calling acceptController; until it does, the roles
     *      rest with this contract, which can do nothing with them. The
     *      ClaimPool operator never transits the deploying address and signs
     *      nothing during deployment. Recommended ceremony (multisig for all
     *      role inputs, operator appointed later by the controller):
     *      docs/PROTOCOL_SPEC.md section 6.
     */
    function deploySystem(
        address _protocolTreasury,
        address _gasManager,
        address _operator,
        bytes32 _eulaHash,
        uint256 _gasFeeBps,
        string calldata _domainName,
        bytes32 _idSalt,
        address[] calldata _tokens
    ) external returns (
        address _sbt,
        address _deposit,
        address _claim
    ) {
        if (sbtContract != address(0)) revert AlreadyDeployed();
        if (_protocolTreasury == address(0) || _gasManager == address(0)) revert InvalidAddress();
        if (_operator == address(0)) revert InvalidAddress();
        if (_eulaHash == bytes32(0)) revert InvalidEulaHash();

        protocolTreasury = _protocolTreasury;
        gasManager = _gasManager;
        deployedAt = block.timestamp;

        SoulBoundToken sbt = new SoulBoundToken(address(this), _idSalt);

        DepositPool deposit = new DepositPool(address(sbt), address(this), _gasFeeBps, _domainName);

        ClaimPool claim = new ClaimPool();

        sbtContract = address(sbt);
        depositPool = address(deposit);
        claimPool = payable(address(claim));

        // Wire every reference while this contract holds all controller roles. A failure in any
        // step reverts the whole deployment with that step's own reason.
        sbt.setDepositPool(address(deposit));
        sbt.setEulaHash(_eulaHash);
        deposit.setClaimPool(address(claim));
        deposit.setProtocolTreasury(_protocolTreasury);
        claim.setDepositPool(address(deposit));
        claim.setGasManager(_gasManager);

        // List each token once and remember which were listed, so the event reports what happened
        address[] memory listed = new address[](_tokens.length);
        uint256 listedCount;
        for (uint256 i = 0; i < _tokens.length;) {
            address token = _tokens[i];
            if (token != address(0) && !deposit.supportedTokens(token)) {
                deposit.addToken(token);
                listed[listedCount] = token;
                unchecked { ++listedCount; }
            }
            unchecked { ++i; }
        }
        assembly { mstore(listed, listedCount) }

        // Appoint the operator and nominate the caller as controller of all three. This contract
        // has no other function that could use the roles it holds until the caller accepts them.
        sbt.transferController(msg.sender);
        deposit.transferController(msg.sender);
        claim.changeOperator(_operator);
        claim.transferController(msg.sender);

        emit SystemDeployed(
            sbtContract,
            depositPool,
            claimPool,
            _protocolTreasury,
            _gasManager,
            block.timestamp
        );
        emit TokensConfigured(listed);

        return (sbtContract, depositPool, claimPool);
    }

    // ─── View Functions ────────────────────────────────────────────────

    /**
     * @notice Addresses, metadata, and link status of the deployed system
     */
    function getDeploymentInfo() external view returns (
        address sbt,
        address deposit,
        address claim,
        address treasury,
        address manager,
        uint256 timestamp,
        string memory ver,
        uint256 chain,
        bool isLinked
    ) {
        return (
            sbtContract,
            depositPool,
            claimPool,
            protocolTreasury,
            gasManager,
            deployedAt,
            VERSION,
            chainId,
            _isSystemLinked()
        );
    }

    /**
     * @dev Live cross-contract link check: SBT ↔ DepositPool wiring,
     *      DepositPool configuration, and ClaimPool's depositPool and
     *      gasManager references.
     */
    function _isSystemLinked() internal view returns (bool) {
        if (sbtContract == address(0) || depositPool == address(0) || claimPool == address(0)) {
            return false;
        }

        SoulBoundToken sbt = SoulBoundToken(sbtContract);
        if (sbt.depositPoolContract() != depositPool || !sbt.isInitialized()) return false;

        DepositPool deposit = DepositPool(payable(depositPool));
        (bool depositConfigured,,) = deposit.getConfiguration();
        if (!depositConfigured) return false;

        ClaimPool claim = ClaimPool(payable(claimPool));
        if (claim.depositPool() != depositPool || claim.gasManager() == address(0)) return false;

        return true;
    }

    /**
     * @notice Live configuration snapshot read from the deployed contracts
     */
    function getSystemConfiguration() external view returns (
        address[3] memory contracts,
        address[2] memory addresses,
        uint256[2] memory metadata
    ) {
        return (
            [sbtContract, depositPool, claimPool],
            [protocolTreasury, gasManager],
            [deployedAt, chainId]
        );
    }
}
