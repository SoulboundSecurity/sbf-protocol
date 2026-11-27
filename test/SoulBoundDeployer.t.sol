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

    function testADeployedSystemIsLinkedAndOfferedToTheCaller() public {
        TestToken usdc = new TestToken();
        TestToken dai = new TestToken();
        address[] memory tokens = new address[](4);
        (tokens[0], tokens[1], tokens[2], tokens[3]) = (address(usdc), address(0), address(dai), address(usdc));

        SoulBoundDeployer factory = new SoulBoundDeployer();
        vm.recordLogs();
        (address s, address d, address c) = factory.deploySystem(TREASURY, GAS_MANAGER, OPERATOR, EULA, 25, DOMAIN, SALT, tokens);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        SoulBoundToken sbt = SoulBoundToken(s);
        DepositPool deposit = DepositPool(payable(d));
        ClaimPool claim = ClaimPool(payable(c));

        // The caller is nominated on all three. Until it accepts, the roles rest with the factory,
        // which can do nothing with them.
        require(sbt.pendingController() == address(this) && sbt.controller() == address(factory), "the identity token is not offered to the caller");
        require(deposit.pendingController() == address(this) && deposit.controller() == address(factory), "the deposit pool is not offered to the caller");
        require(claim.pendingController() == address(this) && claim.controller() == address(factory), "the claim pool is not offered to the caller");
        takeControl(s, d, c);
        require(sbt.controller() == address(this) && deposit.controller() == address(this) && claim.controller() == address(this),
            "the caller could not take the roles");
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
        factory.deploySystem(TREASURY, GAS_MANAGER, OPERATOR, EULA, 25, DOMAIN, SALT, new address[](0));
        refused(
            address(factory),
            abi.encodeCall(SoulBoundDeployer.deploySystem, (TREASURY, GAS_MANAGER, OPERATOR, EULA, 25, DOMAIN, SALT, new address[](0))),
            SoulBoundDeployer.AlreadyDeployed.selector
        );
    }

    function testAMissingRoleOrMissingTermsStopsTheDeployment() public {
        SoulBoundDeployer factory = new SoulBoundDeployer();
        address[] memory none = new address[](0);
        bytes4 noAddress = SoulBoundDeployer.InvalidAddress.selector;
        refused(address(factory), abi.encodeCall(SoulBoundDeployer.deploySystem, (address(0), GAS_MANAGER, OPERATOR, EULA, 25, DOMAIN, SALT, none)), noAddress);
        refused(address(factory), abi.encodeCall(SoulBoundDeployer.deploySystem, (TREASURY, address(0), OPERATOR, EULA, 25, DOMAIN, SALT, none)), noAddress);
        refused(address(factory), abi.encodeCall(SoulBoundDeployer.deploySystem, (TREASURY, GAS_MANAGER, address(0), EULA, 25, DOMAIN, SALT, none)), noAddress);
        refused(
            address(factory),
            abi.encodeCall(SoulBoundDeployer.deploySystem, (TREASURY, GAS_MANAGER, OPERATOR, bytes32(0), 25, DOMAIN, SALT, none)),
            SoulBoundDeployer.InvalidEulaHash.selector
        );
        require(factory.sbtContract() == address(0), "a refused deployment left something behind");
    }

    /// The deploy script's contract: one transaction, after which the roles
    /// are offered to the address named and to nobody else. They rest with a
    /// contract that has no functions until that address takes them.
    function testTheOneShotDeploymentOffersControlToTheNamedControllerOnly() public {
        Actor multisig = new Actor();
        OneShotDeploy shot = new OneShotDeploy(address(multisig), TREASURY, GAS_MANAGER, OPERATOR, EULA, 0, DOMAIN, SALT, new address[](0));
        SoulBoundToken sbt = SoulBoundToken(shot.sbt());
        DepositPool deposit = DepositPool(payable(shot.depositPool()));
        ClaimPool claim = ClaimPool(payable(shot.claimPool()));

        require(sbt.pendingController() == address(multisig) && sbt.controller() == address(shot), "the identity token is not offered to the named controller");
        require(deposit.pendingController() == address(multisig) && deposit.controller() == address(shot), "the deposit pool is not offered to the named controller");
        require(claim.pendingController() == address(multisig) && claim.controller() == address(shot), "the claim pool is not offered to the named controller");
        require(claim.operator() == OPERATOR && claim.gasManager() == GAS_MANAGER, "the roles are not as passed in");
        require(deposit.GAS_FEE_BPS() == 0, "the gas fee is not as passed in");

        // Nobody else can take or use the roles: not this account, not the factory.
        bytes4 no = SoulBoundToken.UnauthorizedAccess.selector;
        refused(address(sbt), abi.encodeCall(SoulBoundToken.acceptController, ()), no);
        refused(address(sbt), abi.encodeCall(SoulBoundToken.setEulaHash, (EULA)), no);
        refused(address(deposit), abi.encodeCall(DepositPool.updateFees, (0, 0)), no);
        refused(address(claim), abi.encodeCall(ClaimPool.changeOperator, (address(this))), no);
        refused(
            address(shot.factory()),
            abi.encodeCall(SoulBoundDeployer.deploySystem, (TREASURY, GAS_MANAGER, OPERATOR, EULA, 0, DOMAIN, SALT, new address[](0))),
            SoulBoundDeployer.AlreadyDeployed.selector
        );

        _accepts(multisig, address(sbt), address(deposit), address(claim));
        require(sbt.controller() == address(multisig) && deposit.controller() == address(multisig) && claim.controller() == address(multisig),
            "the named controller could not take the roles");
        (bool ok,) = multisig.run(address(claim), abi.encodeCall(ClaimPool.changeOperator, (address(this))));
        require(ok && claim.operator() == address(this), "the named controller could not administer");
    }

    function _accepts(Actor who, address s, address d, address c) private {
        bytes memory accept = abi.encodeWithSignature("acceptController()");
        (bool a,) = who.run(s, accept);
        (bool b,) = who.run(d, accept);
        (bool e,) = who.run(c, accept);
        require(a && b && e, "the nominated controller could not take a role");
    }

    function testTheFactoryReportsTheSystemItDeployed() public {
        SoulBoundDeployer factory = new SoulBoundDeployer();
        (,,,,,,,, bool linkedBefore) = factory.getDeploymentInfo();
        require(!linkedBefore, "an unused factory reports a linked system");

        (address s, address d, address c) = factory.deploySystem(TREASURY, GAS_MANAGER, OPERATOR, EULA, 25, DOMAIN, SALT, new address[](0));
        (address sbt, address deposit, address claim, address treasury, address manager, uint256 at, string memory version, uint256 chain, bool linked) =
            factory.getDeploymentInfo();
        require(sbt == s && deposit == d && claim == c, "the factory names other contracts");
        require(treasury == TREASURY && manager == GAS_MANAGER, "the factory names another treasury or gas manager");
        require(at == block.timestamp && chain == block.chainid && linked, "the factory's record of the deployment is wrong");
        require(keccak256(bytes(version)) == keccak256("1.1.0"), "the factory reports another version");

        // Replacing the gas manager is ordinary administration; the system is still linked.
        takeControl(s, d, c);
        ClaimPool(payable(c)).setGasManager(address(0x6A52));
        (,,,,,,,, linked) = factory.getDeploymentInfo();
        require(linked, "a rotated gas manager made a sound system look unlinked");
    }

    /// The deployer chooses the salt that namespaces its members'
    /// identifiers. Two deployments with different salts give one address
    /// different identifiers, and a deployment cannot be made without one.
    function testTheDeployersSaltNamespacesItsIdentifiers() public {
        bytes32 otherSalt = keccak256("another deployment's salt");
        (address first,,) = new SoulBoundDeployer().deploySystem(TREASURY, GAS_MANAGER, OPERATOR, EULA, 25, DOMAIN, SALT, new address[](0));
        (address second,,) = new SoulBoundDeployer().deploySystem(TREASURY, GAS_MANAGER, OPERATOR, EULA, 25, DOMAIN, otherSalt, new address[](0));
        bytes32 id = SoulBoundToken(first).generateSoulboundId(address(this));
        require(id == keccak256(abi.encodePacked(address(this), SALT, block.chainid)), "the identifier is not derived from the salt the deployer chose");
        require(id != SoulBoundToken(second).generateSoulboundId(address(this)), "two deployments give one address the same identifier");

        SoulBoundDeployer factory = new SoulBoundDeployer();
        refused(
            address(factory),
            abi.encodeCall(SoulBoundDeployer.deploySystem, (TREASURY, GAS_MANAGER, OPERATOR, EULA, 25, DOMAIN, bytes32(0), new address[](0))),
            SoulBoundToken.InvalidSalt.selector
        );
    }

    /// The deploy script, run as a deployer runs it: every choice comes from
    /// the environment and the system that results carries exactly those.
    function testTheDeployScriptBuildsWhatTheEnvironmentAsksFor() public {
        Actor multisig = new Actor();
        TestToken usdc = new TestToken();
        vm.setEnv("CONTROLLER", _hex(address(multisig)));
        vm.setEnv("PROTOCOL_TREASURY", _hex(TREASURY));
        vm.setEnv("GAS_MANAGER", _hex(GAS_MANAGER));
        vm.setEnv("OPERATOR", _hex(OPERATOR));
        vm.setEnv("EULA_HASH", _hex(EULA));
        vm.setEnv("GAS_FEE_BPS", "40");
        vm.setEnv("DOMAIN_NAME", "Acme Gift Cards");
        vm.setEnv("ID_SALT", _hex(SALT));
        vm.setEnv("TOKENS", _hex(address(usdc)));

        (address s, address d, address c) = new Deploy().run();
        SoulBoundToken sbt = SoulBoundToken(s);
        DepositPool deposit = DepositPool(payable(d));
        ClaimPool claim = ClaimPool(payable(c));
        require(sbt.pendingController() == address(multisig) && deposit.pendingController() == address(multisig), "control is not offered to CONTROLLER");
        require(claim.pendingController() == address(multisig), "the claim pool is not offered to CONTROLLER");
        require(claim.operator() == OPERATOR && claim.gasManager() == GAS_MANAGER, "the roles are not the ones in the environment");
        require(deposit.protocolTreasury() == TREASURY && deposit.GAS_FEE_BPS() == 40, "the treasury or the gas fee is not as asked");
        require(sbt.currentEulaHash() == EULA && deposit.supportedTokens(address(usdc)), "the terms or the token list is not as asked");
        require(claim.depositPool() == d && deposit.claimPool() == c && sbt.depositPoolContract() == d, "the contracts are not linked to each other");
        (, string memory name,,,,,) = deposit.eip712Domain();
        require(keccak256(bytes(name)) == keccak256("Acme Gift Cards"), "members would sign under a name other than DOMAIN_NAME");
        require(sbt.generateSoulboundId(address(this)) == keccak256(abi.encodePacked(address(this), SALT, block.chainid)),
            "identifiers are not derived from ID_SALT");

        // After mining, Verify runs the same check against the chain, with the addresses added.
        // It does not pass until CONTROLLER has taken the roles: that is the proof it can act.
        vm.setEnv("SBT", _hex(s));
        vm.setEnv("DEPOSIT_POOL", _hex(d));
        vm.setEnv("CLAIM_POOL", _hex(c));
        Verify verify = new Verify();
        refused(address(verify), abi.encodeCall(Verify.run, ()), Checked.NotAsAsked.selector);
        _accepts(multisig, s, d, c);
        verify.run();

        // It refuses a system that is not the one asked for: another controller on record, and a
        // contract that belongs to some other deployment.
        bytes4 no = Checked.NotAsAsked.selector;
        vm.setEnv("CONTROLLER", _hex(address(this)));
        refused(address(verify), abi.encodeCall(Verify.run, ()), no);
        vm.setEnv("CONTROLLER", _hex(address(multisig)));

        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);
        (address strayToken,,) =
            new SoulBoundDeployer().deploySystem(TREASURY, GAS_MANAGER, OPERATOR, EULA, 40, "Acme Gift Cards", SALT, tokens);
        SoulBoundToken(strayToken).acceptController();
        SoulBoundToken(strayToken).transferController(address(multisig));
        (bool taken,) = multisig.run(strayToken, abi.encodeWithSignature("acceptController()"));
        require(taken, "the stray token's role could not be moved");
        vm.setEnv("SBT", _hex(strayToken));
        refused(address(verify), abi.encodeCall(Verify.run, ()), no);
        vm.setEnv("SBT", _hex(s));
        verify.run();
    }

    /// A chain refuses a contract over 24,576 bytes and creation code over
    /// 49,152. The test environment enforces neither, so they are checked
    /// here: the factory carries the creation code of the other three and
    /// has the least room.
    function testEverythingDeployedFitsTheSizeLimits() public {
        uint256 runtimeLimit = 24_576;
        uint256 creationLimit = 49_152;
        OneShotDeploy shot = new OneShotDeploy(address(this), TREASURY, GAS_MANAGER, OPERATOR, EULA, 25, DOMAIN, SALT, new address[](0));
        require(address(shot.factory()).code.length <= runtimeLimit, "the factory is too large to deploy");
        require(shot.sbt().code.length <= runtimeLimit, "the identity token is too large to deploy");
        require(shot.depositPool().code.length <= runtimeLimit, "the deposit pool is too large to deploy");
        require(shot.claimPool().code.length <= runtimeLimit, "the claim pool is too large to deploy");
        require(type(SoulBoundDeployer).creationCode.length <= creationLimit, "the factory's creation code is too large");
        require(type(OneShotDeploy).creationCode.length <= creationLimit, "the one-transaction deployment is too large to send");
    }

    function _hex(address a) private pure returns (string memory) {
        return _hex(abi.encodePacked(a));
    }

    function _hex(bytes32 b) private pure returns (string memory) {
        return _hex(abi.encodePacked(b));
    }

    function _hex(bytes memory data) private pure returns (string memory) {
        bytes memory digits = "0123456789abcdef";
        bytes memory out = new bytes(2 + data.length * 2);
        (out[0], out[1]) = ("0", "x");
        for (uint256 i = 0; i < data.length; i++) {
            out[2 + i * 2] = digits[uint8(data[i]) >> 4];
            out[3 + i * 2] = digits[uint8(data[i]) & 0x0f];
        }
        return string(out);
    }
}
