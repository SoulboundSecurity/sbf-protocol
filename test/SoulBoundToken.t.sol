// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.19;

import "./Harness.sol";

/// @notice SoulBoundToken: joining, the terms gate, the nonce, and who may
///         do what. This contract is the token's controller.
contract SoulBoundTokenTest is Harness {
    SoulBoundToken private sbt;
    Actor private alice;
    Actor private bob;

    function setUp() public {
        sbt = new SoulBoundToken(address(this), SALT);
        alice = new Actor();
        bob = new Actor();
    }

    function _mint(Actor who, bytes32 commitment, bytes32 terms) private returns (bool ok, bytes4 why) {
        return who.run(address(sbt), abi.encodeCall(SoulBoundToken.mintSBT, (commitment, terms)));
    }

    function testNobodyJoinsBeforeTermsAreSetOrWithTheWrongTerms() public {
        (bool ok, bytes4 why) = _mint(alice, bytes32(0), EULA);
        require(!ok && why == SoulBoundToken.EulaNotSet.selector, "joined before any terms were set");
        sbt.setEulaHash(EULA);
        (ok, why) = _mint(alice, bytes32(0), keccak256("other terms"));
        require(!ok && why == SoulBoundToken.EulaMismatch.selector, "joined with terms that are not current");
        (ok,) = _mint(alice, bytes32(0), EULA);
        require(ok && sbt.hasSBT(address(alice)), "could not join with the current terms");
    }

    function testOneIdentityPerAddressDerivedOnChain() public {
        sbt.setEulaHash(EULA);
        _mint(alice, bytes32(uint256(7)), EULA);
        (bool ok, bytes4 why) = _mint(alice, bytes32(uint256(8)), EULA);
        require(!ok && why == SoulBoundToken.SBTAlreadyExists.selector, "one address joined twice");
        _mint(bob, bytes32(uint256(7)), EULA);
        (bytes32 a, uint256 nonceA) = sbt.getAccountData(address(alice));
        (bytes32 b,) = sbt.getAccountData(address(bob));
        require(a == sbt.generateSoulboundId(address(alice)), "the identifier is not the one derived for the address");
        require(a != b, "two addresses share an identifier");
        require(nonceA == 0 && sbt.totalSBTs() == 2, "the starting state is wrong");
    }

    /// An identifier is a public hash of the address, the deployment's
    /// salt and the chain id, so two deployments never give one address
    /// the same identifier.
    function testAnIdentifierIsNamespacedByTheDeploymentsSalt() public {
        require(
            sbt.generateSoulboundId(address(alice)) == keccak256(abi.encodePacked(address(alice), SALT, block.chainid)),
            "the identifier is not derived from the address, the salt and the chain id"
        );
        SoulBoundToken other = new SoulBoundToken(address(this), keccak256("another deployment"));
        require(other.generateSoulboundId(address(alice)) != sbt.generateSoulboundId(address(alice)),
            "two deployments give one address the same identifier");
    }

    function testAMemberUpdatesOnlyTheirOwnCommitment() public {
        sbt.setEulaHash(EULA);
        _mint(alice, bytes32(0), EULA);
        (bool ok,) = alice.run(address(sbt), abi.encodeCall(SoulBoundToken.updateZKPCommitment, (bytes32(uint256(9)))));
        require(ok, "a member could not set their commitment");
        (ok,) = alice.run(address(sbt), abi.encodeCall(SoulBoundToken.updateZKPCommitment, (bytes32(0))));
        (, bytes32 cleared,,,,) = sbt.getSBTData(address(alice));
        require(ok && cleared == bytes32(0), "a member could not clear their commitment");
        refusedFor(bob, address(sbt), abi.encodeCall(SoulBoundToken.updateZKPCommitment, (bytes32(uint256(9)))),
            SoulBoundToken.SBTNotFound.selector);
    }

    function testOnlyTheDepositPoolAdvancesANonce() public {
        sbt.setEulaHash(EULA);
        _mint(alice, bytes32(0), EULA);
        refused(address(sbt), abi.encodeCall(SoulBoundToken.incrementNonce, (address(alice))), SoulBoundToken.UnauthorizedAccess.selector);
        sbt.setDepositPool(address(bob));
        (bool ok,) = bob.run(address(sbt), abi.encodeCall(SoulBoundToken.incrementNonce, (address(alice))));
        (, uint256 nonce) = sbt.getAccountData(address(alice));
        require(ok && nonce == 1, "the deposit pool could not advance the nonce");
        refused(address(sbt), abi.encodeCall(SoulBoundToken.setDepositPool, (address(alice))), SoulBoundToken.DepositPoolAlreadySet.selector);
    }

    function testOnlyTheControllerAdministersAndTheRoleMovesOnAcceptance() public {
        bytes4 no = SoulBoundToken.UnauthorizedAccess.selector;
        bytes memory accept = abi.encodeCall(SoulBoundToken.acceptController, ());
        refusedFor(alice, address(sbt), abi.encodeCall(SoulBoundToken.setEulaHash, (EULA)), no);
        refusedFor(alice, address(sbt), abi.encodeCall(SoulBoundToken.setDepositPool, (address(alice))), no);
        refusedFor(alice, address(sbt), abi.encodeCall(SoulBoundToken.transferController, (address(alice))), no);

        sbt.transferController(address(alice));
        refusedFor(bob, address(sbt), accept, no);
        sbt.setEulaHash(EULA);
        require(sbt.controller() == address(this), "the role moved before it was accepted");

        (bool ok,) = alice.run(address(sbt), accept);
        require(ok && sbt.controller() == address(alice), "the nominee could not take the role");
        refused(address(sbt), abi.encodeCall(SoulBoundToken.setEulaHash, (EULA)), no);
        (ok,) = alice.run(address(sbt), abi.encodeCall(SoulBoundToken.setEulaHash, (keccak256("later terms"))));
        require(ok, "the new controller could not administer");
    }

    /// New terms gate whoever joins next. A member who joined under earlier
    /// terms stays a member under the hash they accepted, until they accept
    /// the current terms themselves.
    function testNewTermsGateNewMembersAndExistingOnesAcceptThemWhenTheyChoose() public {
        bytes32 later = keccak256("later terms");
        sbt.setEulaHash(EULA);
        _mint(alice, bytes32(0), EULA);
        sbt.setEulaHash(later);
        (bool ok, bytes4 why) = _mint(bob, bytes32(0), EULA);
        require(!ok && why == SoulBoundToken.EulaMismatch.selector, "joined under terms that were replaced");
        (ok,) = _mint(bob, bytes32(0), later);
        require(ok, "could not join under the current terms");
        (,,,, bytes32 aliceAccepted, bool aliceExists) = sbt.getSBTData(address(alice));
        (,,,, bytes32 bobAccepted,) = sbt.getSBTData(address(bob));
        require(aliceExists && aliceAccepted == EULA && bobAccepted == later, "a member's accepted terms are not the ones they joined under");

        refusedFor(alice, address(sbt), abi.encodeCall(SoulBoundToken.acceptEula, (EULA)), SoulBoundToken.EulaMismatch.selector);
        refusedFor(new Actor(), address(sbt), abi.encodeCall(SoulBoundToken.acceptEula, (later)), SoulBoundToken.SBTNotFound.selector);
        vm.recordLogs();
        (ok,) = alice.run(address(sbt), abi.encodeCall(SoulBoundToken.acceptEula, (later)));
        Vm.Log memory log = logFrom(vm.getRecordedLogs(), address(sbt), keccak256("EulaAccepted(address,bytes32)"));
        (,,,, aliceAccepted,) = sbt.getSBTData(address(alice));
        require(ok && aliceAccepted == later, "the member's acceptance of the current terms was not recorded");
        require(log.topics[1] == bytes32(uint256(uint160(address(alice)))) && log.topics[2] == later, "the acceptance event is wrong");
    }

    function testJoiningRecordsTheIdentifierTheCommitmentAndTheTerms() public {
        bytes32 commitment = bytes32(uint256(7));
        sbt.setEulaHash(EULA);
        vm.recordLogs();
        _mint(alice, commitment, EULA);
        Vm.Log memory log =
            logFrom(vm.getRecordedLogs(), address(sbt), keccak256("SBTMinted(address,bytes32,bytes32,bytes32,uint256)"));
        bytes32 id = sbt.generateSoulboundId(address(alice));
        require(log.topics[1] == bytes32(uint256(uint160(address(alice)))) && log.topics[2] == id, "the event names another member or identifier");
        (bytes32 loggedCommitment, bytes32 loggedTerms, uint256 at) = abi.decode(log.data, (bytes32, bytes32, uint256));
        require(loggedCommitment == commitment && loggedTerms == EULA && at == block.timestamp, "the event states something else");

        (bytes32 storedId, bytes32 storedCommitment, uint256 nonce, uint256 mintedAt, bytes32 terms, bool exists) =
            sbt.getSBTData(address(alice));
        require(storedId == id && storedCommitment == commitment && terms == EULA, "the stored record differs from the event");
        require(nonce == 0 && mintedAt == block.timestamp && exists, "the stored record is wrong");
    }

    function testAnAddressThatHasNotJoinedHasNoAccount() public {
        sbt.setEulaHash(EULA);
        sbt.setDepositPool(address(bob));
        require(!sbt.hasSBT(address(alice)), "a non-member is reported as a member");
        refused(address(sbt), abi.encodeCall(SoulBoundToken.getAccountData, (address(alice))), SoulBoundToken.SBTNotFound.selector);
        refusedFor(bob, address(sbt), abi.encodeCall(SoulBoundToken.incrementNonce, (address(alice))), SoulBoundToken.SBTNotFound.selector);
        (,,,,, bool exists) = sbt.getSBTData(address(alice));
        require(!exists && sbt.totalSBTs() == 0, "a record exists for a non-member");
    }

    function testNothingIsEverSetToNobodyOrToNoTerms() public {
        bytes4 no = SoulBoundToken.InvalidAddress.selector;
        try new SoulBoundToken(address(0), SALT) {
            revert("a token was created with no controller");
        } catch (bytes memory why) {
            require(bytes4(why) == no, "refused for another reason");
        }
        try new SoulBoundToken(address(this), bytes32(0)) {
            revert("a token was created with no salt");
        } catch (bytes memory why) {
            require(bytes4(why) == SoulBoundToken.InvalidSalt.selector, "refused for another reason");
        }
        refused(address(sbt), abi.encodeCall(SoulBoundToken.transferController, (address(0))), no);
        refused(address(sbt), abi.encodeCall(SoulBoundToken.setDepositPool, (address(0))), no);
        refused(address(sbt), abi.encodeCall(SoulBoundToken.generateSoulboundId, (address(0))), no);
        refused(address(sbt), abi.encodeCall(SoulBoundToken.setEulaHash, (bytes32(0))), SoulBoundToken.EulaMismatch.selector);
        require(sbt.currentEulaHash() == bytes32(0) && sbt.controller() == address(this), "a refused call changed something");
    }
}
