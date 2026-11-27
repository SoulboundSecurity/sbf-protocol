// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.19;

import "../src/SoulBoundDeployer.sol";

/// @notice The cheatcodes this script uses, declared here so it needs no library.
interface ScriptVm {
    function envAddress(string calldata name) external returns (address);
    function envBytes32(string calldata name) external returns (bytes32);
    function envUint(string calldata name) external returns (uint256);
    function envOr(string calldata name, string calldata delim, address[] calldata fallback_)
        external
        returns (address[] memory);
    function startBroadcast() external;
    function stopBroadcast() external;
}

/**
 * @title OneShotDeploy
 * @notice Deploys a whole system in the one transaction that creates this
 *         contract, and leaves the controller roles with `controller`.
 * @dev Whoever calls SoulBoundDeployer.deploySystem becomes controller of
 *      the system. Here that caller is this contract, inside its own
 *      constructor: it creates the factory, deploys, and hands all three
 *      controller roles on before the transaction ends. There is no moment
 *      at which the factory exists and has not been used, and the account
 *      that sends the transaction never holds a role. This contract holds
 *      nothing afterwards; it records the addresses and has no functions.
 */
contract OneShotDeploy {
    SoulBoundDeployer public immutable factory;
    address public immutable sbt;
    address public immutable depositPool;
    address public immutable claimPool;

    constructor(
        address controller,
        address protocolTreasury,
        address gasManager,
        address operator,
        bytes32 eulaHash,
        uint256 gasFeeBps,
        address[] memory tokens
    ) {
        factory = new SoulBoundDeployer();
        (address s, address d, address c) =
            factory.deploySystem(protocolTreasury, gasManager, operator, eulaHash, gasFeeBps, tokens);
        SoulBoundToken(s).transferController(controller);
        DepositPool(payable(d)).transferController(controller);
        ClaimPool(payable(c)).transferController(controller);
        (sbt, depositPool, claimPool) = (s, d, c);
    }
}

/**
 * @title Deploy
 * @notice forge script scripts/Deploy.s.sol --rpc-url $RPC_URL --broadcast
 * @dev Reads the deployment's choices from the environment, deploys in one
 *      transaction, and refuses to report success unless the system is in
 *      the state that was asked for. Supply the sending key the way your
 *      own key handling requires (a hardware signer, a keystore); this
 *      script never reads a private key.
 *
 *      CONTROLLER         who administers the system: a multisig
 *      PROTOCOL_TREASURY  where protocol fees go
 *      GAS_MANAGER        who sends and tops up the gas fund
 *      OPERATOR           who pays redemptions
 *      EULA_HASH          the terms hash members accept when they join
 *      GAS_FEE_BPS        the gas fee, fixed for the life of the system; 0 to 500
 *      TOKENS             ERC-20s to list, comma separated; optional (ETH is always listed)
 */
contract Deploy {
    ScriptVm private constant vm = ScriptVm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    error NotAsDeployed(string what);

    function run() external returns (address sbt, address depositPool, address claimPool) {
        address controller = vm.envAddress("CONTROLLER");
        address treasury = vm.envAddress("PROTOCOL_TREASURY");
        address gasManager = vm.envAddress("GAS_MANAGER");
        address operator = vm.envAddress("OPERATOR");
        bytes32 eulaHash = vm.envBytes32("EULA_HASH");
        uint256 gasFeeBps = vm.envUint("GAS_FEE_BPS");
        address[] memory tokens = vm.envOr("TOKENS", ",", new address[](0));

        vm.startBroadcast();
        OneShotDeploy deployed = new OneShotDeploy(controller, treasury, gasManager, operator, eulaHash, gasFeeBps, tokens);
        vm.stopBroadcast();

        (sbt, depositPool, claimPool) = (deployed.sbt(), deployed.depositPool(), deployed.claimPool());
        SoulBoundToken s = SoulBoundToken(sbt);
        DepositPool d = DepositPool(payable(depositPool));
        ClaimPool c = ClaimPool(payable(claimPool));

        if (s.controller() != controller) revert NotAsDeployed("identity token controller");
        if (d.controller() != controller) revert NotAsDeployed("deposit pool controller");
        if (c.controller() != controller) revert NotAsDeployed("claim pool controller");
        if (c.operator() != operator) revert NotAsDeployed("operator");
        if (c.gasManager() != gasManager) revert NotAsDeployed("gas manager");
        if (d.protocolTreasury() != treasury) revert NotAsDeployed("treasury");
        if (d.GAS_FEE_BPS() != gasFeeBps) revert NotAsDeployed("gas fee");
        if (s.currentEulaHash() != eulaHash) revert NotAsDeployed("terms hash");
        if (!d.isConfigured() || !s.isInitialized()) revert NotAsDeployed("links");
        for (uint256 i = 0; i < tokens.length; i++) {
            if (tokens[i] != address(0) && !d.supportedTokens(tokens[i])) revert NotAsDeployed("token list");
        }
    }
}
