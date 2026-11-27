// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.19;

import "./Harness.sol";
import "../scripts/Deploy.s.sol";

/// @notice SoulBoundDeployer: what a deployed system looks like, and what
///         stops a deployment.
contract SoulBoundDeployerTest is Harness {
    address private constant TREASURY = address(0x7EA5);
    address private constant GAS_MANAGER = address(0x6A5);
    address private constant OPERATOR = address(0x0BE7);

    function testADeployedSystemIsLinkedAndInTheCallersHands() public {
        TestToken usdc = new TestToken();
        TestToken dai = new TestToken();
        address[] memory tokens = new address[](4);
        (tokens[0], tokens[1], tokens[2], tokens[3]) = (address(usdc), address(0), address(dai), address(usdc));

        SoulBoundDeployer factory = new SoulBoundDeployer();
        vm.recordLogs();
        (address s, address d, address c) = factory.deploySystem(TREASURY, GAS_MANAGER, OPERATOR, EULA, 25, tokens);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        SoulBoundToken sbt = SoulBoundToken(s);
        DepositPool deposit = DepositPool(payable(d));
        ClaimPool claim = ClaimPool(payable(c));

        require(sbt.controller() == address(this), "the caller does not control the identity token");
        require(deposit.controller() == address(this), "the caller does not control the deposit pool");
        require(claim.controller() == address(this), "the caller does not control the claim pool");
        require(claim.operator() == OPERATOR, "the operator is not the one passed in");
        require(claim.gasManager() == GAS_MANAGER, "the gas manager is not the one passed in");
        require(deposit.protocolTreasury() == TREASURY, "the treasury is not the one passed in");
        require(claim.depositPool() == d && deposit.claimPool() == c, "the pools are not linked to each other");
        require(sbt.currentEulaHash() == EULA, "the terms were not set");
        require(deposit.GAS_FEE_BPS() == 25, "the gas fee is not the one passed in");
        require(deposit.isConfigured() && sbt.isInitialized(), "the system is not ready");

        require(deposit.supportedTokens(address(usdc)) && deposit.supportedTokens(address(dai)), "a token was not listed");
        require(deposit.getTokenList().length == 3, "the list holds something other than ETH and the two tokens");

        // The event names the tokens that were listed: each once, and not the zero entry.
        bytes32 topic = keccak256("TokensConfigured(address[])");
        bool found;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(factory) && logs[i].topics[0] == topic) {
                address[] memory listed = abi.decode(logs[i].data, (address[]));
                require(listed.length == 2 && listed[0] == address(usdc) && listed[1] == address(dai),
                    "the event does not name exactly the tokens that were listed");
                found = true;
            }
        }
        require(found, "the event was not emitted");
    }

    function testAFactoryDeploysOnce() public {
        SoulBoundDeployer factory = new SoulBoundDeployer();
        factory.deploySystem(TREASURY, GAS_MANAGER, OPERATOR, EULA, 25, new address[](0));
        refused(
            address(factory),
            abi.encodeCall(SoulBoundDeployer.deploySystem, (TREASURY, GAS_MANAGER, OPERATOR, EULA, 25, new address[](0))),
            SoulBoundDeployer.AlreadyDeployed.selector
        );
    }

    function testAMissingRoleOrMissingTermsStopsTheDeployment() public {
        SoulBoundDeployer factory = new SoulBoundDeployer();
        address[] memory none = new address[](0);
        bytes4 noAddress = SoulBoundDeployer.InvalidAddress.selector;
        refused(address(factory), abi.encodeCall(SoulBoundDeployer.deploySystem, (address(0), GAS_MANAGER, OPERATOR, EULA, 25, none)), noAddress);
        refused(address(factory), abi.encodeCall(SoulBoundDeployer.deploySystem, (TREASURY, address(0), OPERATOR, EULA, 25, none)), noAddress);
        refused(address(factory), abi.encodeCall(SoulBoundDeployer.deploySystem, (TREASURY, GAS_MANAGER, address(0), EULA, 25, none)), noAddress);
        refused(
            address(factory),
            abi.encodeCall(SoulBoundDeployer.deploySystem, (TREASURY, GAS_MANAGER, OPERATOR, bytes32(0), 25, none)),
            SoulBoundDeployer.InvalidEulaHash.selector
        );
        require(factory.sbtContract() == address(0), "a refused deployment left something behind");
    }

    /// The deploy script's contract: one transaction, and the controller
    /// roles end with the address named, never with whoever sent it.
    function testTheOneShotDeploymentHandsControlStraightToTheNamedController() public {
        Actor multisig = new Actor();
        OneShotDeploy shot = new OneShotDeploy(address(multisig), TREASURY, GAS_MANAGER, OPERATOR, EULA, 0, new address[](0));
        SoulBoundToken sbt = SoulBoundToken(shot.sbt());
        DepositPool deposit = DepositPool(payable(shot.depositPool()));
        ClaimPool claim = ClaimPool(payable(shot.claimPool()));

        require(sbt.controller() == address(multisig), "the identity token is not with the named controller");
        require(deposit.controller() == address(multisig), "the deposit pool is not with the named controller");
        require(claim.controller() == address(multisig), "the claim pool is not with the named controller");
        require(claim.operator() == OPERATOR && claim.gasManager() == GAS_MANAGER, "the roles are not as passed in");
        require(deposit.GAS_FEE_BPS() == 0, "the gas fee is not as passed in");

        // Neither this account, nor the helper, nor the factory can administer anything afterwards.
        bytes4 no = SoulBoundToken.UnauthorizedAccess.selector;
        refused(address(sbt), abi.encodeCall(SoulBoundToken.setEulaHash, (EULA)), no);
        refused(address(deposit), abi.encodeCall(DepositPool.updateFees, (0, 0)), no);
        refused(address(claim), abi.encodeCall(ClaimPool.changeOperator, (address(this))), no);
        refused(
            address(shot.factory()),
            abi.encodeCall(SoulBoundDeployer.deploySystem, (TREASURY, GAS_MANAGER, OPERATOR, EULA, 0, new address[](0))),
            SoulBoundDeployer.AlreadyDeployed.selector
        );
    }
}
