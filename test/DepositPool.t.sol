// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.19;

import "../src/SoulBoundDeployer.sol";

/// @notice The cheatcodes these tests use, declared here so the tests need no library.
interface Vm {
    function addr(uint256 privateKey) external returns (address);
    function sign(uint256 privateKey, bytes32 digest) external returns (uint8 v, bytes32 r, bytes32 s);
    function prank(address caller) external;
    function startPrank(address caller) external;
    function stopPrank() external;
    function deal(address who, uint256 balance) external;
}

/// @notice The gas fee is chosen when a system is deployed and fixed from
///         then on. Zero is allowed. No test library: a failed require
///         fails the test. This contract deploys each system and so is its
///         controller.
contract DepositPoolGasFeeTest {
    Vm private constant vm = Vm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);
    address private constant ETH = address(0);
    address private constant TREASURY = address(0x7EA5);
    uint256 private constant MEMBER_KEY = 0xA11CE;
    bytes32 private constant EULA = keccak256("terms");

    function _deploy(uint256 gasFeeBps) private returns (SoulBoundToken sbt, DepositPool deposit, ClaimPool claim) {
        SoulBoundDeployer factory = new SoulBoundDeployer();
        (address s, address d, address c) =
            factory.deploySystem(TREASURY, address(0x6A5), address(0x0BE7), EULA, gasFeeBps, new address[](0));
        return (SoulBoundToken(s), DepositPool(payable(d)), ClaimPool(payable(c)));
    }

    /// A member joins, deposits 5 ETH and generates a 1 ETH code.
    function _generateOneEth(SoulBoundToken sbt, DepositPool deposit) private returns (address member) {
        member = vm.addr(MEMBER_KEY);
        vm.deal(member, 10 ether);
        vm.startPrank(member);
        sbt.mintSBT(bytes32(uint256(1)), EULA);
        deposit.depositETH{ value: 5 ether }();
        vm.stopPrank();

        (, uint256 nonce) = sbt.getAccountData(member);
        bytes32 structHash = keccak256(
            abi.encode(
                deposit.getAttestationTypehash(),
                member,
                ETH,
                uint256(1 ether),
                uint8(DepositPool.FeeTier.CHARITABLE),
                nonce,
                keccak256("I attest this withdrawal is for charitable, donation, or personal gift purposes")
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", deposit.getDomainSeparator(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(MEMBER_KEY, digest);
        vm.prank(member);
        deposit.generateOTU(ETH, 1 ether, DepositPool.FeeTier.CHARITABLE, abi.encodePacked(r, s, v));
    }

    function _check(uint256 gasFeeBps, uint256 expectedGasFee) private {
        (SoulBoundToken sbt, DepositPool deposit, ClaimPool claim) = _deploy(gasFeeBps);
        require(deposit.GAS_FEE_BPS() == gasFeeBps, "the gas fee is not the one the deployment chose");
        (, uint256 quotedGasFee,, uint256 quotedTotal) = deposit.calculateFees(1 ether, DepositPool.FeeTier.CHARITABLE);
        require(quotedGasFee == expectedGasFee, "the quote does not use the deployment's gas fee");

        address member = _generateOneEth(sbt, deposit);
        uint256 protocolFee = 0.01 ether;
        require(quotedTotal == 1 ether + protocolFee + expectedGasFee, "the quoted total is wrong");
        require(deposit.getBalance(member, ETH) == 5 ether - quotedTotal, "the member was not debited the quoted total");
        require(claim.redemptionBalance(ETH) == 1 ether, "the face value did not reach the redemption balance");
        require(claim.gasFundBalance(ETH) == expectedGasFee, "the gas fund did not receive the gas fee");
        require(address(claim).balance == 1 ether + expectedGasFee, "the pool's holdings and its books differ");
    }

    function testADeploymentMayTakeNoGasFee() public {
        _check(0, 0);
    }

    function testADeploymentSetsItsOwnGasFee() public {
        _check(40, 0.004 ether);
    }

    function testAQuarterPercentBehavesAsItAlwaysDid() public {
        _check(25, 0.0025 ether);
    }

    function testTheCapIsAllowedAndOneAboveItIsNot() public {
        (, DepositPool atCap,) = _deploy(500);
        require(atCap.GAS_FEE_BPS() == 500, "the cap itself was refused");

        SoulBoundDeployer factory = new SoulBoundDeployer();
        try factory.deploySystem(TREASURY, address(0x6A5), address(0x0BE7), EULA, 501, new address[](0)) {
            revert("a gas fee above the cap was accepted");
        } catch (bytes memory why) {
            require(bytes4(why) == DepositPool.FeeTooHigh.selector, "refused for another reason");
        }
        require(factory.sbtContract() == address(0), "a system was left half deployed");
    }
}
