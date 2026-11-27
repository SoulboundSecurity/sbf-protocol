// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.19;

import "../src/SoulBoundDeployer.sol";

/// @notice The cheatcodes this script uses, declared here so it needs no library.
interface ScriptVm {
    function envAddress(string calldata name) external returns (address);
    function envBytes32(string calldata name) external returns (bytes32);
    function envUint(string calldata name) external returns (uint256);
    function envString(string calldata name) external returns (string memory);
    function envOr(string calldata name, string calldata delim, address[] calldata fallback_)
        external
        returns (address[] memory);
    function startBroadcast() external;
    function stopBroadcast() external;
}

/**
 * @title OneShotDeploy
 * @notice Deploys a whole system in the one transaction that creates this
 *         contract, and nominates `controller` for the controller role on
 *         all three contracts.
 * @dev Whoever calls SoulBoundDeployer.deploySystem is nominated controller
 *      of the system. Here that caller is this contract, inside its own
 *      constructor: it creates the factory, deploys, takes the three roles
 *      and nominates `controller` for each before the transaction ends.
 *      There is no moment at which the factory exists and has not been
 *      used, and the account that sends the transaction never holds or is
 *      offered a role.
 *
 *      The roles then rest with this contract until `controller` calls
 *      acceptController on each of the three. This contract has no
 *      functions, so in that interval nothing can be administered by
 *      anyone, and a `controller` that cannot act can never take the
 *      roles: the remedy for a wrong address is a fresh deployment, made
 *      before the system is put to use.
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
        string memory domainName,
        bytes32 idSalt,
        address[] memory tokens
    ) {
        factory = new SoulBoundDeployer();
        (address s, address d, address c) =
            factory.deploySystem(protocolTreasury, gasManager, operator, eulaHash, gasFeeBps, domainName, idSalt, tokens);
        SoulBoundToken(s).acceptController();
        DepositPool(d).acceptController();
        ClaimPool(payable(c)).acceptController();
        SoulBoundToken(s).transferController(controller);
        DepositPool(d).transferController(controller);
        ClaimPool(payable(c)).transferController(controller);
        (sbt, depositPool, claimPool) = (s, d, c);
    }
}

/**
 * @title Checked
 * @notice What a system must look like to be the one that was asked for.
 *         Shared by the deployment and by the verification after it.
 * @dev    CONTROLLER         who administers the system: a multisig
 *         PROTOCOL_TREASURY  where protocol fees go
 *         GAS_MANAGER        who sends and tops up the gas fund
 *         OPERATOR           who pays redemptions
 *         EULA_HASH          the terms hash members accept when they join
 *         GAS_FEE_BPS        the gas fee, fixed for the life of the system; 0 to 500
 *         DOMAIN_NAME        the deployment's name: what members see in their wallet when they
 *                            sign; fixed for the life of the system
 *         ID_SALT            your own salt for member identifiers: any 32-byte value unique to
 *                            this deployment (cast keccak "a phrase of your own"); fixed for
 *                            the life of the system
 *         TOKENS             ERC-20s to list, comma separated; optional (ETH is always listed)
 */
abstract contract Checked {
    ScriptVm internal constant vm = ScriptVm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    struct Asked {
        address controller;
        address treasury;
        address gasManager;
        address operator;
        bytes32 eulaHash;
        uint256 gasFeeBps;
        string domainName;
        bytes32 idSalt;
        address[] tokens;
    }

    error NotAsAsked(string what);

    function _asked() internal returns (Asked memory a) {
        a.controller = vm.envAddress("CONTROLLER");
        a.treasury = vm.envAddress("PROTOCOL_TREASURY");
        a.gasManager = vm.envAddress("GAS_MANAGER");
        a.operator = vm.envAddress("OPERATOR");
        a.eulaHash = vm.envBytes32("EULA_HASH");
        a.gasFeeBps = vm.envUint("GAS_FEE_BPS");
        a.domainName = vm.envString("DOMAIN_NAME");
        a.idSalt = vm.envBytes32("ID_SALT");
        a.tokens = vm.envOr("TOKENS", ",", new address[](0));
    }

    /// Reverts unless the three contracts are linked to each other and carry exactly what was asked.
    /// `accepted` says which state is expected: the controller has taken the roles, or is nominated.
    function _check(Asked memory a, address sbt, address depositPool, address claimPool, bool accepted) internal view {
        SoulBoundToken s = SoulBoundToken(sbt);
        DepositPool d = DepositPool(depositPool);
        ClaimPool c = ClaimPool(payable(claimPool));

        if ((accepted ? s.controller() : s.pendingController()) != a.controller) revert NotAsAsked("identity token controller");
        if ((accepted ? d.controller() : d.pendingController()) != a.controller) revert NotAsAsked("deposit pool controller");
        if ((accepted ? c.controller() : c.pendingController()) != a.controller) revert NotAsAsked("claim pool controller");
        if (c.operator() != a.operator) revert NotAsAsked("operator");
        if (c.gasManager() != a.gasManager) revert NotAsAsked("gas manager");
        if (d.protocolTreasury() != a.treasury) revert NotAsAsked("treasury");
        if (d.GAS_FEE_BPS() != a.gasFeeBps) revert NotAsAsked("gas fee");
        if (s.currentEulaHash() != a.eulaHash) revert NotAsAsked("terms hash");
        (, string memory name,,,,,) = d.eip712Domain();
        if (keccak256(bytes(name)) != keccak256(bytes(a.domainName))) revert NotAsAsked("domain name");
        if (s.generateSoulboundId(sbt) != keccak256(abi.encodePacked(sbt, a.idSalt, block.chainid))) revert NotAsAsked("identifier salt");
        if (s.depositPoolContract() != depositPool || address(d.sbtContract()) != sbt) revert NotAsAsked("identity token link");
        if (d.claimPool() != claimPool || c.depositPool() != depositPool) revert NotAsAsked("pool link");
        for (uint256 i = 0; i < a.tokens.length; i++) {
            if (a.tokens[i] != address(0) && !d.supportedTokens(a.tokens[i])) revert NotAsAsked("token list");
        }
    }
}

/**
 * @title Deploy
 * @notice forge script scripts/Deploy.s.sol --tc Deploy --rpc-url $RPC_URL --broadcast
 * @dev Reads the deployment's choices from the environment (listed on
 *      Checked) and deploys in one transaction. Supply the sending key the
 *      way your own key handling requires (a hardware signer, a keystore);
 *      this script never reads a private key.
 *
 *      CONTROLLER is nominated, not appointed: it takes the roles by
 *      calling acceptController on each of the three contracts.
 *
 *      The check at the end runs inside this script, before the transaction
 *      is sent, against the same values it was given. It proves the code
 *      assigns what the environment asked for. It cannot catch a wrong
 *      value in the environment, and it does not read the mined chain: run
 *      Verify for that, before any address is published.
 */
contract Deploy is Checked {
    function run() external returns (address sbt, address depositPool, address claimPool) {
        Asked memory a = _asked();

        vm.startBroadcast();
        OneShotDeploy deployed = new OneShotDeploy(
            a.controller, a.treasury, a.gasManager, a.operator, a.eulaHash, a.gasFeeBps, a.domainName, a.idSalt, a.tokens
        );
        vm.stopBroadcast();

        (sbt, depositPool, claimPool) = (deployed.sbt(), deployed.depositPool(), deployed.claimPool());
        _check(a, sbt, depositPool, claimPool, false);
    }
}

/**
 * @title Verify
 * @notice forge script scripts/Deploy.s.sol --tc Verify --rpc-url $RPC_URL
 * @dev Reads a deployed system from the chain and reverts unless it is the
 *      one asked for, with the controller roles accepted. Sends nothing.
 *      Run it after the deployment is mined and CONTROLLER has called
 *      acceptController on all three contracts,
 *      with SBT, DEPOSIT_POOL and CLAIM_POOL set to the deployed addresses
 *      and the other values taken from the record they came from (the
 *      multisig's own, the signed terms), not copied from the shell that
 *      deployed: a mistyped controller compared with itself always passes.
 */
contract Verify is Checked {
    function run() external {
        _check(_asked(), vm.envAddress("SBT"), vm.envAddress("DEPOSIT_POOL"), vm.envAddress("CLAIM_POOL"), true);
    }
}
