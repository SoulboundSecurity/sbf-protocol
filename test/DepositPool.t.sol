// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.19;

import "./Harness.sol";

/// @notice DepositPool: deposits, generating a code, fees, withdrawal, and
///         who may do what. This contract deploys each system and so is its
///         controller.
contract DepositPoolTest is Harness {
    address private constant TREASURY = address(0x7EA5);
    uint256 private constant MEMBER_KEY = 0xA11CE;

    SoulBoundToken private sbt;
    DepositPool private deposit;
    ClaimPool private claim;
    TestToken private usdc;
    address private member;
    Actor private stranger;

    function _deploy(uint256 gasFeeBps) private {
        usdc = new TestToken();
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);
        SoulBoundDeployer factory = new SoulBoundDeployer();
        (address s, address d, address c) =
            factory.deploySystem(TREASURY, address(0x6A5), address(0x0BE7), EULA, gasFeeBps, DOMAIN, SALT, tokens);
        (sbt, deposit, claim) = (SoulBoundToken(s), DepositPool(payable(d)), ClaimPool(payable(c)));
        takeControl(s, d, c);

        member = vm.addr(MEMBER_KEY);
        vm.deal(member, 10 ether);
        usdc.mint(member, 1_000e6);
        vm.startPrank(member);
        sbt.mintSBT(bytes32(uint256(1)), EULA);
        deposit.depositETH{ value: 5 ether }();
        usdc.approve(address(deposit), 1_000e6);
        deposit.deposit(address(usdc), 1_000e6);
        vm.stopPrank();
    }

    function setUp() public {
        stranger = new Actor();
        _deploy(25);
    }

    function _quote(uint256 amount) private view returns (uint256 gasFee, uint256 total) {
        (, gasFee,, total) = deposit.calculateFees(amount, DepositPool.FeeTier.CHARITABLE);
    }

    function _generate(address token, uint256 amount, uint256 maxTotal) private {
        bytes memory sig = attest(sbt, deposit, MEMBER_KEY, token, amount);
        vm.prank(member);
        deposit.generateOTU(token, amount, DepositPool.FeeTier.CHARITABLE, maxTotal, sig);
    }

    // ─── Generating a code ─────────────────────────────────────────────

    function testACodeSplitsIntoFaceValueGasFeeAndProtocolFee() public {
        (uint256 gasFee, uint256 total) = _quote(1 ether);
        _generate(ETH, 1 ether, total);
        require(deposit.getBalance(member, ETH) == 5 ether - total, "the member was not debited the quoted total");
        require(TREASURY.balance == 0.01 ether, "the protocol fee did not reach the treasury");
        require(claim.redemptionBalance(ETH) == 1 ether, "the face value did not reach the redemption balance");
        require(claim.gasFundBalance(ETH) == gasFee && gasFee == 0.0025 ether, "the gas fee did not reach the gas fund");
        require(address(claim).balance == 1 ether + gasFee, "the pool's holdings and its books differ");
    }

    function testACodeInATokenSplitsTheSameWay() public {
        (uint256 gasFee, uint256 total) = _quote(100e6);
        _generate(address(usdc), 100e6, total);
        require(total == 101_250_000, "100 USDC at 1.25% is not 101.25");
        require(usdc.balanceOf(TREASURY) == 1e6, "the protocol fee did not reach the treasury");
        require(claim.redemptionBalance(address(usdc)) == 100e6 && claim.gasFundBalance(address(usdc)) == gasFee, "the books are wrong");
        require(usdc.balanceOf(address(claim)) == 100e6 + gasFee, "the pool's holdings and its books differ");
    }

    function testAnAttestationWorksOnceAndOnlyForItsSigner() public {
        (, uint256 total) = _quote(1 ether);
        bytes memory sig = attest(sbt, deposit, MEMBER_KEY, ETH, 1 ether);
        vm.prank(member);
        deposit.generateOTU(ETH, 1 ether, DepositPool.FeeTier.CHARITABLE, total, sig);
        vm.prank(member);
        try deposit.generateOTU(ETH, 1 ether, DepositPool.FeeTier.CHARITABLE, total, sig) {
            revert("an attestation was used twice");
        } catch (bytes memory why) {
            require(bytes4(why) == DepositPool.InvalidAttestation.selector, "refused for another reason");
        }
        bytes memory forged = attestAs(sbt, deposit, 0xBADD, member, ETH, 1 ether);
        vm.prank(member);
        try deposit.generateOTU(ETH, 1 ether, DepositPool.FeeTier.CHARITABLE, total, forged) {
            revert("someone else's signature was accepted");
        } catch (bytes memory why) {
            require(bytes4(why) == DepositPool.InvalidAttestation.selector, "refused for another reason");
        }
    }

    // ─── The member's bound on what is debited ─────────────────────────

    function testAFeeRaisedBetweenTheQuoteAndTheCallIsRefused() public {
        (, uint256 quoted) = _quote(1 ether);
        bytes memory sig = attest(sbt, deposit, MEMBER_KEY, ETH, 1 ether);
        deposit.updateFees(500, 500);
        vm.prank(member);
        try deposit.generateOTU(ETH, 1 ether, DepositPool.FeeTier.CHARITABLE, quoted, sig) {
            revert("the member was debited more than the quoted total");
        } catch (bytes memory why) {
            require(bytes4(why) == DepositPool.TotalExceedsMax.selector, "refused for another reason");
        }
        require(deposit.getBalance(member, ETH) == 5 ether, "the member's balance moved");
    }

    function testAMemberWhoAcceptsTheHigherFeeCanStillGenerate() public {
        deposit.updateFees(500, 500);
        (, uint256 higher) = _quote(1 ether);
        _generate(ETH, 1 ether, higher);
        require(deposit.getBalance(member, ETH) == 5 ether - higher, "the debit is not the accepted total");
    }

    /// The view and the call must agree to the last unit, including where
    /// each fee rounds down on its own.
    function testTheViewAgreesWithTheCallAtARoundingEdge() public {
        uint256 amount = 399;
        (, uint256 total) = _quote(amount);
        require(total == amount + 3, "the quote does not round each fee down on its own");
        vm.prank(member);
        deposit.emergencyWithdraw(address(usdc));
        usdc.mint(member, total);
        vm.startPrank(member);
        usdc.approve(address(deposit), total);
        deposit.deposit(address(usdc), total);
        vm.stopPrank();
        require(deposit.canGenerateOTU(member, address(usdc), amount, DepositPool.FeeTier.CHARITABLE), "the view says no where the call succeeds");
        _generate(address(usdc), amount, total);
        require(deposit.getBalance(member, address(usdc)) == 0, "the call did not take exactly the quoted total");
    }

    // ─── The gas fee is each deployment's choice ───────────────────────

    function testADeploymentMayTakeNoGasFee() public {
        _deploy(0);
        (uint256 gasFee, uint256 total) = _quote(1 ether);
        require(deposit.GAS_FEE_BPS() == 0 && gasFee == 0 && total == 1.01 ether, "the quote charges a gas fee");
        _generate(ETH, 1 ether, total);
        require(claim.gasFundBalance(ETH) == 0 && claim.redemptionBalance(ETH) == 1 ether, "the books are wrong");
    }

    function testADeploymentSetsItsOwnGasFee() public {
        _deploy(40);
        (uint256 gasFee, uint256 total) = _quote(1 ether);
        require(gasFee == 0.004 ether, "the quote does not use the deployment's gas fee");
        _generate(ETH, 1 ether, total);
        require(claim.gasFundBalance(ETH) == 0.004 ether, "the gas fund did not receive the gas fee");
    }

    function testTheGasFeeCapIsAllowedAndOneAboveItIsNot() public {
        _deploy(500);
        require(deposit.GAS_FEE_BPS() == 500, "the cap itself was refused");
        SoulBoundDeployer factory = new SoulBoundDeployer();
        try factory.deploySystem(TREASURY, address(0x6A5), address(0x0BE7), EULA, 501, DOMAIN, SALT, new address[](0)) {
            revert("a gas fee above the cap was accepted");
        } catch (bytes memory why) {
            require(bytes4(why) == DepositPool.FeeTooHigh.selector, "refused for another reason");
        }
        require(factory.sbtContract() == address(0), "a system was left half deployed");
    }

    // ─── Withdrawal ────────────────────────────────────────────────────

    function testAMemberWithdrawsTheirWholeBalanceWithNoFee() public {
        vm.prank(member);
        deposit.emergencyWithdraw(ETH);
        require(member.balance == 10 ether, "the member did not get their ETH back in full");
        require(deposit.getBalance(member, ETH) == 0, "a balance was left behind");
    }

    function testWithdrawalWorksAfterATokenIsTakenOffTheList() public {
        deposit.removeToken(address(usdc));
        vm.prank(member);
        deposit.emergencyWithdraw(address(usdc));
        require(usdc.balanceOf(member) == 1_000e6, "the member did not get their tokens back");
        vm.prank(member);
        try deposit.emergencyWithdraw(address(usdc)) {
            revert("an empty balance was withdrawn");
        } catch (bytes memory why) {
            require(bytes4(why) == DepositPool.InsufficientBalance.selector, "refused for another reason");
        }
    }

    // ─── Who may do what ───────────────────────────────────────────────

    function testOnlyMembersDepositGenerateAndWithdraw() public {
        bytes4 no = DepositPool.UnauthorizedAccess.selector;
        vm.deal(address(stranger), 1 ether);
        (bool ok, bytes4 why) = stranger.run{ value: 1 ether }(address(deposit), abi.encodeCall(DepositPool.depositETH, ()));
        require(!ok && why == no, "a non-member deposited");
        refusedFor(stranger, address(deposit), abi.encodeCall(DepositPool.deposit, (address(usdc), 1e6)), no);
        refusedFor(stranger, address(deposit),
            abi.encodeCall(DepositPool.generateOTU, (ETH, 1 ether, DepositPool.FeeTier.CHARITABLE, type(uint256).max, "")), no);
        refusedFor(stranger, address(deposit), abi.encodeCall(DepositPool.emergencyWithdraw, (ETH)), no);
    }

    function testOnlyTheControllerAdministers() public {
        bytes4 no = DepositPool.UnauthorizedAccess.selector;
        refusedFor(stranger, address(deposit), abi.encodeCall(DepositPool.addToken, (address(stranger))), no);
        refusedFor(stranger, address(deposit), abi.encodeCall(DepositPool.removeToken, (address(usdc))), no);
        refusedFor(stranger, address(deposit), abi.encodeCall(DepositPool.updateFees, (0, 0)), no);
        refusedFor(stranger, address(deposit), abi.encodeCall(DepositPool.toggleCommercial, (true)), no);
        refusedFor(stranger, address(deposit), abi.encodeCall(DepositPool.setProtocolTreasury, (address(stranger))), no);
        refusedFor(stranger, address(deposit), abi.encodeCall(DepositPool.transferController, (address(stranger))), no);
        refusedFor(stranger, address(deposit), abi.encodeCall(DepositPool.setClaimPool, (address(stranger))), no);
    }

    function testTheControllersPowersAreBounded() public {
        refused(address(deposit), abi.encodeCall(DepositPool.updateFees, (501, 0)), DepositPool.FeeTooHigh.selector);
        refused(address(deposit), abi.encodeCall(DepositPool.updateFees, (0, 501)), DepositPool.FeeTooHigh.selector);
        refused(address(deposit), abi.encodeCall(DepositPool.removeToken, (ETH)), DepositPool.InvalidAddress.selector);
        refused(address(deposit), abi.encodeCall(DepositPool.setClaimPool, (address(stranger))), DepositPool.AlreadyConfigured.selector);
        (, uint256 total) = _quote(1 ether);
        bytes memory sig = attest(sbt, deposit, MEMBER_KEY, ETH, 1 ether);
        vm.prank(member);
        try deposit.generateOTU(ETH, 1 ether, DepositPool.FeeTier.COMMERCIAL, total * 2, sig) {
            revert("the commercial tier was used while disabled");
        } catch (bytes memory why) {
            require(bytes4(why) == DepositPool.CommercialDisabled.selector, "refused for another reason");
        }
    }

    function testATreasuryIsNeverAPool() public {
        refused(address(deposit), abi.encodeCall(DepositPool.setProtocolTreasury, (address(deposit))), DepositPool.InvalidAddress.selector);
        refused(address(deposit), abi.encodeCall(DepositPool.setProtocolTreasury, (address(claim))), DepositPool.InvalidAddress.selector);
        refused(address(deposit), abi.encodeCall(DepositPool.setProtocolTreasury, (address(0))), DepositPool.InvalidAddress.selector);
        deposit.setProtocolTreasury(address(stranger));
        require(deposit.protocolTreasury() == address(stranger), "a real treasury was refused");
    }

    // ─── What a signature must be ──────────────────────────────────────

    function _refusedGenerate(address token, uint256 amount, DepositPool.FeeTier tier, bytes memory sig, bytes4 why, string memory what)
        private
    {
        vm.prank(member);
        try deposit.generateOTU(token, amount, tier, type(uint256).max, sig) {
            revert(what);
        } catch (bytes memory reason) {
            require(bytes4(reason) == why, "refused for another reason");
        }
    }

    /// Only one encoding of a member's signature is accepted: 65 bytes, the
    /// low half of the curve order, v of 27 or 28.
    function testASignatureOfTheWrongShapeIsRefused() public {
        DepositPool.FeeTier tier = DepositPool.FeeTier.CHARITABLE;
        bytes4 no = DepositPool.InvalidAttestation.selector;
        bytes32 digest = attestationDigest(sbt, deposit, member, ETH, 1 ether, tier);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(MEMBER_KEY, digest);

        _refusedGenerate(ETH, 1 ether, tier, abi.encodePacked(r, s), no, "a 64-byte signature was accepted");
        _refusedGenerate(ETH, 1 ether, tier, abi.encodePacked(r, s, v, uint8(0)), no, "a 66-byte signature was accepted");
        _refusedGenerate(ETH, 1 ether, tier, abi.encodePacked(r, s, uint8(v - 27)), no, "a v of 0 or 1 was accepted");
        _refusedGenerate(ETH, 1 ether, tier, "", no, "an empty signature was accepted");

        // The mirror of a valid signature recovers the same signer, so only the low-s rule refuses it.
        uint256 order = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
        bytes32 highS = bytes32(order - uint256(s));
        uint8 otherV = v == 27 ? 28 : 27;
        require(ecrecover(digest, otherV, r, highS) == member, "the mirror signature does not recover the member");
        _refusedGenerate(ETH, 1 ether, tier, abi.encodePacked(r, highS, otherV), no, "a high-s signature was accepted");

        vm.prank(member);
        deposit.generateOTU(ETH, 1 ether, tier, type(uint256).max, abi.encodePacked(r, s, v));
        require(claim.redemptionBalance(ETH) == 1 ether, "the well-formed signature was refused");
    }

    /// A signature covers one amount, one token, one tier and one deployment.
    function testAnAttestationIsBoundToItsAmountTokenTierAndDeployment() public {
        deposit.toggleCommercial(true);
        bytes4 no = DepositPool.InvalidAttestation.selector;
        bytes memory sig = attest(sbt, deposit, MEMBER_KEY, ETH, 100e6);
        _refusedGenerate(ETH, 100e6 + 1, DepositPool.FeeTier.CHARITABLE, sig, no, "used for another amount");
        _refusedGenerate(address(usdc), 100e6, DepositPool.FeeTier.CHARITABLE, sig, no, "used for another token");
        _refusedGenerate(ETH, 100e6, DepositPool.FeeTier.COMMERCIAL, sig, no, "used for another tier");

        _deploy(25);
        _refusedGenerate(ETH, 100e6, DepositPool.FeeTier.CHARITABLE, sig, no, "used in another deployment");
    }

    /// Each deployment signs under its own name: the name its members see
    /// in their wallet. It is readable from the chain as EIP-5267 defines,
    /// it is part of what is signed, and a deployment cannot be made
    /// without one.
    function testTheSigningDomainCarriesTheDeploymentsOwnName() public {
        (bytes1 fields, string memory name, string memory version, uint256 chain, address verifier, bytes32 salt, uint256[] memory extensions) =
            deposit.eip712Domain();
        require(fields == hex"0f" && salt == bytes32(0) && extensions.length == 0, "the domain declares fields it does not have");
        require(keccak256(bytes(name)) == keccak256(bytes(DOMAIN)), "the domain's name is not the one the deployment chose");
        require(keccak256(bytes(version)) == keccak256("1") && chain == block.chainid && verifier == address(deposit),
            "the domain's version, chain or contract is wrong");
        bytes32 typehash = keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
        require(
            deposit.getDomainSeparator() == keccak256(abi.encode(typehash, keccak256(bytes(DOMAIN)), keccak256("1"), block.chainid, address(deposit))),
            "the separator is not built from the name the contract reports"
        );

        // The same attestation signed under any other name is not this deployment's.
        bytes32 otherDomain = keccak256(abi.encode(typehash, keccak256("SoulBound Finance"), keccak256("1"), block.chainid, address(deposit)));
        bytes32 structHash = keccak256(
            abi.encode(deposit.getAttestationTypehash(), member, ETH, 1 ether, uint8(0), uint256(0), keccak256(bytes(CHARITABLE_PURPOSE)))
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(MEMBER_KEY, keccak256(abi.encodePacked("\x19\x01", otherDomain, structHash)));
        _refusedGenerate(ETH, 1 ether, DepositPool.FeeTier.CHARITABLE, abi.encodePacked(r, s, v), DepositPool.InvalidAttestation.selector,
            "a signature made under another name was accepted");

        bytes4 noName = DepositPool.InvalidDomainName.selector;
        try new DepositPool(address(sbt), address(this), 25, "") {
            revert("a pool was created with no name to sign under");
        } catch (bytes memory why) {
            require(bytes4(why) == noName, "refused for another reason");
        }
        SoulBoundDeployer factory = new SoulBoundDeployer();
        try factory.deploySystem(TREASURY, address(0x6A5), address(0x0BE7), EULA, 25, "", SALT, new address[](0)) {
            revert("a system was deployed with no name to sign under");
        } catch (bytes memory why) {
            require(bytes4(why) == noName, "refused for another reason");
        }
    }

    function testTheCommercialTierChargesItsOwnFeeOnceEnabled() public {
        DepositPool.FeeTier tier = DepositPool.FeeTier.COMMERCIAL;
        deposit.toggleCommercial(true);
        (uint256 protocolFee,,, uint256 total) = deposit.calculateFees(1 ether, tier);
        require(protocolFee == 0.02 ether && total == 1.0225 ether, "the commercial quote is wrong");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(MEMBER_KEY, attestationDigest(sbt, deposit, member, ETH, 1 ether, tier));
        vm.prank(member);
        deposit.generateOTU(ETH, 1 ether, tier, total, abi.encodePacked(r, s, v));
        require(TREASURY.balance == 0.02 ether, "the commercial fee did not reach the treasury");
        require(deposit.getBalance(member, ETH) == 5 ether - total, "the member was not debited the commercial total");
    }

    // ─── What the pool refuses at the door ─────────────────────────────

    function _refusedForMember(uint256 value, bytes memory data, bytes4 why, string memory what) private {
        vm.prank(member);
        (bool ok, bytes memory reason) = address(deposit).call{ value: value }(data);
        require(!ok, what);
        require(reason.length >= 4 && bytes4(reason) == why, "refused for another reason");
    }

    function testDepositsAndCodesAreRefusedForNothingAndForUnlistedTokens() public {
        TestToken unlisted = new TestToken();
        bytes4 none = DepositPool.InvalidAmount.selector;
        bytes4 notListed = DepositPool.UnsupportedToken.selector;
        DepositPool.FeeTier tier = DepositPool.FeeTier.CHARITABLE;

        _refusedForMember(0, abi.encodeCall(DepositPool.deposit, (address(usdc), 0)), none, "a deposit of nothing was taken");
        _refusedForMember(0, abi.encodeCall(DepositPool.depositETH, ()), none, "an ETH deposit of nothing was taken");
        _refusedForMember(0, abi.encodeCall(DepositPool.deposit, (ETH, 1)), DepositPool.InvalidAddress.selector,
            "ETH was deposited through the token path");
        _refusedForMember(0, abi.encodeCall(DepositPool.deposit, (address(unlisted), 1)), notListed, "an unlisted token was deposited");
        _refusedForMember(0, abi.encodeCall(DepositPool.generateOTU, (ETH, 0, tier, type(uint256).max, "")), none,
            "a code for nothing was generated");
        _refusedForMember(0, abi.encodeCall(DepositPool.generateOTU, (address(unlisted), 1, tier, type(uint256).max, "")), notListed,
            "a code in an unlisted token was generated");

        bytes memory sig = attest(sbt, deposit, MEMBER_KEY, address(usdc), 1_000e6);
        _refusedForMember(0, abi.encodeCall(DepositPool.generateOTU, (address(usdc), 1_000e6, tier, type(uint256).max, sig)),
            DepositPool.InsufficientBalance.selector, "a code was generated without the balance to cover its fees");

        // Taking a token off the list stops new deposits and new codes in it, and nothing else.
        deposit.removeToken(address(usdc));
        sig = attest(sbt, deposit, MEMBER_KEY, address(usdc), 1e6);
        _refusedForMember(0, abi.encodeCall(DepositPool.deposit, (address(usdc), 1)), notListed, "a delisted token was deposited");
        _refusedForMember(0, abi.encodeCall(DepositPool.generateOTU, (address(usdc), 1e6, tier, type(uint256).max, sig)), notListed,
            "a code in a delisted token was generated");
        require(deposit.getBalance(member, address(usdc)) == 1_000e6, "the member's balance moved");
    }

    /// A DepositPool that has not been wired to a ClaimPool and a treasury
    /// takes deposits and gives them back, and generates nothing.
    function testNoCodeIsGeneratedBeforeTheSystemIsWired() public {
        SoulBoundToken bareSbt = new SoulBoundToken(address(this), SALT);
        DepositPool bare = new DepositPool(address(bareSbt), address(this), 25, DOMAIN);
        bareSbt.setEulaHash(EULA);
        bareSbt.setDepositPool(address(bare));
        vm.startPrank(member);
        bareSbt.mintSBT(bytes32(0), EULA);
        bare.depositETH{ value: 1 ether }();
        vm.stopPrank();

        bytes memory sig = attest(bareSbt, bare, MEMBER_KEY, ETH, 0.5 ether);
        require(!bare.canGenerateOTU(member, ETH, 0.5 ether, DepositPool.FeeTier.CHARITABLE), "the view says a code can be generated");
        vm.prank(member);
        try bare.generateOTU(ETH, 0.5 ether, DepositPool.FeeTier.CHARITABLE, type(uint256).max, sig) {
            revert("a code was generated with nowhere for the funds to go");
        } catch (bytes memory why) {
            require(bytes4(why) == DepositPool.ContractNotConfigured.selector, "refused for another reason");
        }
        vm.prank(member);
        bare.emergencyWithdraw(ETH);
        require(bare.getBalance(member, ETH) == 0 && address(bare).balance == 0, "the member could not leave an unwired pool");
    }

    /// ETH sent to the pool outside depositETH would be credited to nobody,
    /// so the pool does not take it.
    function testPlainEthSentToThePoolIsRefused() public {
        vm.prank(member);
        (bool ok,) = address(deposit).call{ value: 1 ether }("");
        require(!ok, "the pool took ETH it credits to nobody");
        vm.deal(address(stranger), 1 ether);
        (ok,) = stranger.run{ value: 1 ether }(address(deposit), "");
        require(!ok && address(deposit).balance == 5 ether, "the pool took ETH it credits to nobody");
    }

    /// The treasury and the ClaimPool are never the same address and never
    /// the pool itself, whichever of the two a hand deployment sets first.
    function testTheClaimPoolIsNeverTheTreasuryOrThePoolItself() public {
        DepositPool bare = new DepositPool(address(sbt), address(this), 25, DOMAIN);
        bare.setProtocolTreasury(TREASURY);
        bytes4 no = DepositPool.InvalidAddress.selector;
        refused(address(bare), abi.encodeCall(DepositPool.setClaimPool, (TREASURY)), no);
        refused(address(bare), abi.encodeCall(DepositPool.setClaimPool, (address(bare))), no);
        refused(address(bare), abi.encodeCall(DepositPool.setClaimPool, (address(0))), no);
        bare.setClaimPool(address(claim));
        require(bare.claimPool() == address(claim), "a real claim pool was refused");
    }

    /// A deployment that charges nothing sends nothing to its treasury: a
    /// token that rejects zero-value transfers still works, and so does a
    /// treasury that cannot receive.
    function testACodeWithNoProtocolFeeSendsNothingToTheTreasury() public {
        _deploy(0);
        deposit.updateFees(0, 0);
        deposit.setProtocolTreasury(address(new Refuser()));
        (, uint256 total) = _quote(1 ether);
        require(total == 1 ether, "a deployment with no fees quoted one");
        _generate(ETH, 1 ether, total);
        require(claim.redemptionBalance(ETH) == 1 ether, "the ETH code was not generated");

        NoZeroToken strict = new NoZeroToken();
        deposit.addToken(address(strict));
        strict.mint(member, 100e6);
        vm.startPrank(member);
        strict.approve(address(deposit), 100e6);
        deposit.deposit(address(strict), 100e6);
        vm.stopPrank();
        _generate(address(strict), 100e6, 100e6);
        require(claim.redemptionBalance(address(strict)) == 100e6 && strict.balanceOf(address(claim)) == 100e6,
            "the token code was not generated");
    }

    /// The token list is a record of every token ever listed, each once.
    function testATokenTakenOffAndPutBackIsListedOnce() public {
        require(deposit.getTokenList().length == 2, "the list does not start as ETH and one token");
        deposit.removeToken(address(usdc));
        deposit.addToken(address(usdc));
        deposit.addToken(address(usdc));
        require(deposit.getTokenList().length == 2 && deposit.supportedTokens(address(usdc)), "a relisted token entered the list twice");

        vm.recordLogs();
        deposit.removeToken(address(stranger));
        require(vm.getRecordedLogs().length == 0, "removing a token that was never listed wrote an event");
    }

    // ─── Failure and ordering ──────────────────────────────────────────

    /// A treasury that refuses ETH stops codes in ETH and debits nobody.
    /// The member's way out does not pass through the treasury.
    function testATreasuryThatRefusesFeesDebitsNobodyAndCannotBlockTheExit() public {
        deposit.setProtocolTreasury(address(new Refuser()));
        bytes memory sig = attest(sbt, deposit, MEMBER_KEY, ETH, 1 ether);
        _refusedForMember(0, abi.encodeCall(DepositPool.generateOTU, (ETH, 1 ether, DepositPool.FeeTier.CHARITABLE, type(uint256).max, sig)),
            DepositPool.TransferFailed.selector, "a code was generated although the fee could not be paid");
        (, uint256 nonce) = sbt.getAccountData(member);
        require(deposit.getBalance(member, ETH) == 5 ether && nonce == 0, "a refused code left a mark on the member");
        require(address(claim).balance == 0 && claim.redemptionBalance(ETH) == 0, "a refused code reached the claim pool");

        vm.prank(member);
        deposit.emergencyWithdraw(ETH);
        require(member.balance == 10 ether, "the member could not leave");
    }

    /// The balance is cleared before the member is paid. A member that asks
    /// again while being paid gets its own balance once, and nobody else's.
    function testAMemberThatReEntersWhileWithdrawingGetsItsBalanceOnce() public {
        ReenteringMember greedy = new ReenteringMember();
        vm.deal(address(this), 2 ether);
        greedy.join{ value: 2 ether }(sbt, deposit, EULA);
        require(address(deposit).balance == 7 ether, "the pool does not hold both members' ETH");

        greedy.leave();
        require(greedy.asked() && !greedy.paidAgain(), "one balance was withdrawn twice");
        require(address(greedy).balance == 2 ether, "the member did not get exactly its own balance");
        require(address(deposit).balance == 5 ether && deposit.getBalance(member, ETH) == 5 ether, "another member's ETH moved");
        (uint256 booked,, uint256 held) = deposit.getPoolStats(ETH);
        require(booked == held, "the pool holds something other than what its books say");
    }

    // ─── What the pool records ─────────────────────────────────────────

    /// The event is the attestation's on-chain trace. It must come from the
    /// pool and state the member, the token, the split, the tier and the
    /// nonce the signature was made for plus one.
    function testACodesEventStatesTheSplitTheTierAndTheNonce() public {
        (uint256 gasFee, uint256 total) = _quote(100e6);
        vm.recordLogs();
        _generate(address(usdc), 100e6, total);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        Vm.Log memory log =
            logFrom(logs, address(deposit), keccak256("OTUGenerated(address,address,uint256,uint256,uint256,uint8,uint256)"));
        require(log.topics[1] == bytes32(uint256(uint160(member))), "the event names another member");
        require(log.topics[2] == bytes32(uint256(uint160(address(usdc)))), "the event names another token");
        (uint256 amount, uint256 protocolFee, uint256 gas, uint8 tier, uint256 nonce) =
            abi.decode(log.data, (uint256, uint256, uint256, uint8, uint256));
        require(amount == 100e6 && protocolFee == 1e6 && gas == gasFee, "the event states another split");
        require(tier == uint8(DepositPool.FeeTier.CHARITABLE) && nonce == 1, "the event states another tier or nonce");

        Vm.Log memory received = logFrom(logs, address(claim), keccak256("FundsReceived(address,uint256,uint256)"));
        (uint256 face, uint256 forGas) = abi.decode(received.data, (uint256, uint256));
        require(face == 100e6 && forGas == gasFee, "the claim pool recorded another split");
        (, uint256 current) = sbt.getAccountData(member);
        require(current == 1 && deposit.totalOTUsGenerated() == 1, "the nonce or the count did not advance by one");
    }

    // ─── Roles ─────────────────────────────────────────────────────────

    /// The role moves when the nominee accepts it, and not before.
    function testTheControllerRoleMovesOnlyWhenTheNomineeAcceptsIt() public {
        bytes4 no = DepositPool.UnauthorizedAccess.selector;
        bytes memory accept = abi.encodeCall(DepositPool.acceptController, ());
        refused(address(deposit), abi.encodeCall(DepositPool.transferController, (address(0))), DepositPool.InvalidAddress.selector);

        // A nomination made in error is simply replaced: the wrong address never held anything.
        deposit.transferController(address(0xBAD));
        deposit.transferController(address(stranger));
        deposit.updateFees(60, 60);
        require(deposit.controller() == address(this) && deposit.charitableFeeBps() == 60, "the role moved before it was accepted");
        refused(address(deposit), accept, no);

        (bool ok,) = stranger.run(address(deposit), accept);
        require(ok && deposit.controller() == address(stranger) && deposit.pendingController() == address(0), "the nominee could not take the role");
        refused(address(deposit), abi.encodeCall(DepositPool.updateFees, (0, 0)), no);
        (ok,) = stranger.run(address(deposit), abi.encodeCall(DepositPool.updateFees, (50, 50)));
        require(ok && deposit.charitableFeeBps() == 50, "the new controller could not administer");
    }

    // ─── For any amount and any fee ────────────────────────────────────

    /// The quote, the view and the call agree to the last unit for any
    /// amount and any fee a controller can set, and both pools hold exactly
    /// what their books say afterwards.
    function testFuzzTheQuoteIsExactlyWhatIsDebitedAndWhereItGoes(uint256 amount, uint256 feeBps) public {
        amount = 1 + (amount % 900e6);
        feeBps = feeBps % 501;
        deposit.updateFees(feeBps, feeBps);
        DepositPool.FeeTier tier = DepositPool.FeeTier.CHARITABLE;
        (uint256 protocolFee, uint256 gasFee,, uint256 total) = deposit.calculateFees(amount, tier);

        bytes memory sig = attest(sbt, deposit, MEMBER_KEY, address(usdc), amount);
        _refusedForMember(0, abi.encodeCall(DepositPool.generateOTU, (address(usdc), amount, tier, total - 1, sig)),
            DepositPool.TotalExceedsMax.selector, "the member was debited more than the bound they set");
        require(deposit.canGenerateOTU(member, address(usdc), amount, tier), "the view says no where the call succeeds");
        vm.prank(member);
        deposit.generateOTU(address(usdc), amount, tier, total, sig);

        require(deposit.getBalance(member, address(usdc)) == 1_000e6 - total, "the debit is not the quoted total");
        require(usdc.balanceOf(TREASURY) == protocolFee, "the treasury did not receive exactly the protocol fee");
        require(claim.redemptionBalance(address(usdc)) == amount && claim.gasFundBalance(address(usdc)) == gasFee,
            "the claim pool's books are not the face value and the gas fee");
        require(usdc.balanceOf(address(claim)) == amount + gasFee, "the claim pool's holdings and its books differ");
        require(usdc.balanceOf(address(deposit)) == deposit.totalDeposited(address(usdc)), "the deposit pool's holdings and its books differ");
        require(deposit.totalDeposited(address(usdc)) == 1_000e6 - total, "the deposit pool's books are wrong");
    }
}

/// @notice A member that is a contract and, while its withdrawal is being
///         paid, asks to withdraw again.
contract ReenteringMember {
    DepositPool private pool;
    bool public asked;
    bool public paidAgain;

    function join(SoulBoundToken sbt, DepositPool _pool, bytes32 terms) external payable {
        pool = _pool;
        sbt.mintSBT(bytes32(0), terms);
        _pool.depositETH{ value: msg.value }();
    }

    function leave() external {
        pool.emergencyWithdraw(address(0));
    }

    receive() external payable {
        if (asked) return;
        asked = true;
        (paidAgain,) = address(pool).call(abi.encodeCall(DepositPool.emergencyWithdraw, (address(0))));
    }
}

/// @notice A token that refuses a transfer of nothing, as some do.
contract NoZeroToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(amount > 0, "zero transfer");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        require(amount > 0, "zero transfer");
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}
