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
        sbt = new SoulBoundToken(address(this));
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

    function testAMemberUpdatesOnlyTheirOwnCommitment() public {
        sbt.setEulaHash(EULA);
        _mint(alice, bytes32(0), EULA);
        (bool ok,) = alice.run(address(sbt), abi.encodeCall(SoulBoundToken.updateZKPCommitment, (bytes32(uint256(9)))));
        require(ok, "a member could not set their commitment");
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

    function testOnlyTheControllerAdministers() public {
        bytes4 no = SoulBoundToken.UnauthorizedAccess.selector;
        refusedFor(alice, address(sbt), abi.encodeCall(SoulBoundToken.setEulaHash, (EULA)), no);
        refusedFor(alice, address(sbt), abi.encodeCall(SoulBoundToken.setDepositPool, (address(alice))), no);
        refusedFor(alice, address(sbt), abi.encodeCall(SoulBoundToken.transferController, (address(alice))), no);
        sbt.transferController(address(alice));
        refused(address(sbt), abi.encodeCall(SoulBoundToken.setEulaHash, (EULA)), no);
        (bool ok,) = alice.run(address(sbt), abi.encodeCall(SoulBoundToken.setEulaHash, (EULA)));
        require(ok, "the new controller could not administer");
    }
}
