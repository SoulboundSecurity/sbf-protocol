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
            factory.deploySystem(TREASURY, address(0x6A5), address(0x0BE7), EULA, gasFeeBps, tokens);
        (sbt, deposit, claim) = (SoulBoundToken(s), DepositPool(payable(d)), ClaimPool(payable(c)));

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
        try factory.deploySystem(TREASURY, address(0x6A5), address(0x0BE7), EULA, 501, new address[](0)) {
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
}
