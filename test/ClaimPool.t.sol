// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.19;

import "./Harness.sol";

/// @notice ClaimPool: redemptions, the gas fund, and who may do what.
///         This contract is the pool's controller, operator and gas manager
///         and, standing in for the DepositPool, its source of funds.
contract ClaimPoolTest is Harness {
    ClaimPool private pool;
    TestToken private usdc;
    TestToken private dai;
    Actor private recipient;
    Actor private stranger;

    function setUp() public {
        pool = new ClaimPool();
        usdc = new TestToken();
        dai = new TestToken();
        recipient = new Actor();
        stranger = new Actor();
        pool.setDepositPool(address(this));
        pool.setGasManager(address(this));
        pool.setApprovedTarget(address(recipient), true);
        usdc.mint(address(pool), 1_100e6);
        pool.receiveFunds(address(usdc), 1_000e6, 100e6);
        dai.mint(address(pool), 50e18);
        pool.receiveFunds(address(dai), 0, 50e18);
        pool.receiveFundsETH{ value: 10 ether }(9 ether, 1 ether);
    }

    receive() external payable { }

    // ─── Redemptions ───────────────────────────────────────────────────

    function testARedemptionPaysOnceAndOnlyOnce() public {
        bytes32 hash = keccak256("code 1");
        pool.processRedemption(address(recipient), address(usdc), 250e6, hash);
        require(usdc.balanceOf(address(recipient)) == 250e6, "the recipient was not paid");
        require(pool.redemptionBalance(address(usdc)) == 750e6, "the redemption balance is wrong");
        require(pool.gasFundBalance(address(usdc)) == 100e6, "the gas fund moved");
        require(pool.isRedeemed(hash), "the hash was not marked");
        refused(
            address(pool),
            abi.encodeCall(ClaimPool.processRedemption, (address(recipient), address(usdc), 250e6, hash)),
            ClaimPool.AlreadyRedeemed.selector
        );
        require(usdc.balanceOf(address(recipient)) == 250e6, "the same hash paid twice");
    }

    function testARedemptionInEthPays() public {
        pool.processRedemption(address(recipient), ETH, 2 ether, keccak256("eth code"));
        require(address(recipient).balance == 2 ether, "the recipient was not paid");
        require(pool.redemptionBalance(ETH) == 7 ether, "the redemption balance is wrong");
    }

    function testTheRedemptionBalanceIsTheCeilingAndTheGasFundIsNotPartOfIt() public {
        refused(
            address(pool),
            abi.encodeCall(ClaimPool.processRedemption, (address(recipient), address(usdc), 1_000e6 + 1, keccak256("x"))),
            ClaimPool.InsufficientBalance.selector
        );
        refused(
            address(pool),
            abi.encodeCall(ClaimPool.processRedemption, (address(recipient), address(usdc), 0, keccak256("x"))),
            ClaimPool.InvalidAmount.selector
        );
    }

    function testARedemptionIsNeverPaidToNobodyOrToAPool() public {
        address[3] memory bad = [address(0), address(pool), address(this)];
        for (uint256 i = 0; i < bad.length; i++) {
            refused(
                address(pool),
                abi.encodeCall(ClaimPool.processRedemption, (bad[i], address(usdc), 1e6, keccak256(abi.encode(i)))),
                ClaimPool.InvalidAddress.selector
            );
        }
        require(usdc.balanceOf(address(pool)) == 1_100e6, "funds moved");
    }

    /// A batch never reverts for one bad item: it pays the good ones and
    /// skips the rest, leaving a skipped item's hash unused.
    function testABatchPaysTheGoodItemsAndSkipsTheBadOnesWithoutReverting() public {
        bytes32 spent = keccak256("already paid");
        pool.processRedemption(address(recipient), address(usdc), 10e6, spent);

        address[] memory to = new address[](6);
        uint256[] memory amounts = new uint256[](6);
        bytes32[] memory hashes = new bytes32[](6);
        Actor second = new Actor();
        (to[0], amounts[0], hashes[0]) = (address(recipient), 100e6, keccak256("a"));
        (to[1], amounts[1], hashes[1]) = (address(second), 200e6, keccak256("b"));
        (to[2], amounts[2], hashes[2]) = (address(recipient), 50e6, spent);
        (to[3], amounts[3], hashes[3]) = (address(recipient), 0, keccak256("zero amount"));
        (to[4], amounts[4], hashes[4]) = (address(0), 5e6, keccak256("zero recipient"));
        (to[5], amounts[5], hashes[5]) = (address(pool), 5e6, keccak256("pool recipient"));

        pool.batchProcessRedemptions(to, address(usdc), amounts, hashes);

        require(usdc.balanceOf(address(recipient)) == 110e6, "the first recipient's total is wrong");
        require(usdc.balanceOf(address(second)) == 200e6, "the second recipient was not paid");
        require(pool.redemptionBalance(address(usdc)) == 1_000e6 - 310e6, "the redemption balance is wrong");
        require(pool.isRedeemed(hashes[0]) && pool.isRedeemed(hashes[1]), "a paid item's hash was not marked");
        require(!pool.isRedeemed(hashes[3]) && !pool.isRedeemed(hashes[4]) && !pool.isRedeemed(hashes[5]),
            "a skipped item's hash was used up");
        require(usdc.balanceOf(address(pool)) == 1_100e6 - 310e6, "the pool paid a skipped item");
    }

    function testABatchIsBoundedInSizeAndShape() public {
        address[] memory to = new address[](51);
        refused(
            address(pool),
            abi.encodeCall(ClaimPool.batchProcessRedemptions, (to, address(usdc), new uint256[](51), new bytes32[](51))),
            ClaimPool.InvalidArrayLength.selector
        );
        refused(
            address(pool),
            abi.encodeCall(ClaimPool.batchProcessRedemptions, (new address[](2), address(usdc), new uint256[](1), new bytes32[](2))),
            ClaimPool.InvalidArrayLength.selector
        );
    }

    // ─── The gas fund ──────────────────────────────────────────────────

    function testTheGasFeeIsSentToAnApprovedRecipient() public {
        pool.useGasFund(address(usdc), 40e6, address(recipient), "swap to ETH");
        require(usdc.balanceOf(address(recipient)) == 40e6, "the gas fee did not arrive");
        require(pool.gasFundBalance(address(usdc)) == 60e6, "the gas fund is wrong");
        require(pool.redemptionBalance(address(usdc)) == 1_000e6, "redemption funds moved");
    }

    function testEthFromTheGasFundPaysARecipient() public {
        pool.useGasFund(ETH, 0.4 ether, address(recipient), "operator gas");
        require(address(recipient).balance == 0.4 ether, "the ETH did not arrive");
        require(pool.gasFundBalance(ETH) == 0.6 ether, "the gas fund is wrong");
        require(pool.redemptionBalance(ETH) == 9 ether, "redemption funds moved");
    }

    function testTheGasFundIsTheCeilingHoweverMuchThePoolHolds() public {
        refused(
            address(pool),
            abi.encodeCall(ClaimPool.useGasFund, (address(usdc), 100e6 + 1, address(recipient), "x")),
            ClaimPool.InsufficientBalance.selector
        );
        refused(
            address(pool),
            abi.encodeCall(ClaimPool.useGasFund, (ETH, 1 ether + 1, address(recipient), "x")),
            ClaimPool.InsufficientBalance.selector
        );
        require(usdc.balanceOf(address(pool)) == 1_100e6 && address(pool).balance == 10 ether, "funds moved");
    }

    function testOnlyApprovedRecipientsAreReachable() public {
        refused(
            address(pool),
            abi.encodeCall(ClaimPool.useGasFund, (address(usdc), 1e6, address(stranger), "x")),
            ClaimPool.TargetNotWhitelisted.selector
        );
        pool.setApprovedTarget(address(recipient), false);
        refused(
            address(pool),
            abi.encodeCall(ClaimPool.useGasFund, (address(usdc), 1e6, address(recipient), "x")),
            ClaimPool.TargetNotWhitelisted.selector
        );
    }

    /// The pool executes nothing for the gas manager. Even with a pool token
    /// approved as a recipient, the token only receives a transfer: it is
    /// never called as the pool, so the pool's balance of it cannot move
    /// and no allowance over it can appear.
    function testAPoolTokenApprovedAsARecipientOnlyReceivesATransfer() public {
        pool.setApprovedTarget(address(usdc), true);
        pool.useGasFund(address(dai), 1e18, address(usdc), "mistaken recipient");
        require(dai.balanceOf(address(usdc)) == 1e18, "the transfer did not happen");
        require(usdc.balanceOf(address(pool)) == 1_100e6, "the pool's own balance of the recipient token moved");
        require(usdc.allowance(address(pool), address(this)) == 0, "an allowance appeared");
    }

    /// A deployment that takes no gas fee still funds its operations: the
    /// gas manager deposits ETH and sends it where it is needed.
    function testADeploymentWithNoGasFeeIsFundedByDeposit() public {
        ClaimPool bare = new ClaimPool();
        bare.setDepositPool(address(this));
        bare.setGasManager(address(this));
        bare.setApprovedTarget(address(recipient), true);
        require(bare.gasFundBalance(ETH) == 0, "the gas fund did not start empty");
        bare.depositGasFundETH{ value: 2 ether }();
        (bool ok,) = address(bare).call{ value: 1 ether }("");
        require(ok && bare.gasFundBalance(ETH) == 3 ether, "the top-up was not credited");
        bare.useGasFund(ETH, 3 ether, address(recipient), "operator gas");
        require(address(recipient).balance == 3 ether, "the ETH did not arrive");
    }

    // ─── Who may do what ───────────────────────────────────────────────

    function testOnlyTheOperatorRedeems() public {
        bytes4 no = ClaimPool.UnauthorizedAccess.selector;
        refusedFor(stranger, address(pool),
            abi.encodeCall(ClaimPool.processRedemption, (address(recipient), address(usdc), 1e6, keccak256("x"))), no);
        refusedFor(stranger, address(pool),
            abi.encodeCall(ClaimPool.batchProcessRedemptions, (new address[](1), address(usdc), new uint256[](1), new bytes32[](1))), no);
    }

    function testOnlyTheGasManagerSpendsOrTopsUp() public {
        bytes4 no = ClaimPool.UnauthorizedAccess.selector;
        refusedFor(stranger, address(pool), abi.encodeCall(ClaimPool.useGasFund, (address(usdc), 1e6, address(recipient), "x")), no);
        refusedFor(stranger, address(pool), abi.encodeCall(ClaimPool.depositGasFundETH, ()), no);
        (bool ok,) = stranger.run{ value: 1 ether }(address(pool), "");
        require(!ok, "ETH from a stranger was accepted");
    }

    function testOnlyTheControllerAdministers() public {
        bytes4 no = ClaimPool.UnauthorizedAccess.selector;
        refusedFor(stranger, address(pool), abi.encodeCall(ClaimPool.changeOperator, (address(stranger))), no);
        refusedFor(stranger, address(pool), abi.encodeCall(ClaimPool.setGasManager, (address(stranger))), no);
        refusedFor(stranger, address(pool), abi.encodeCall(ClaimPool.setApprovedTarget, (address(stranger), true)), no);
        refusedFor(stranger, address(pool), abi.encodeCall(ClaimPool.transferController, (address(stranger))), no);
        refusedFor(stranger, address(pool), abi.encodeCall(ClaimPool.setDepositPool, (address(stranger))), no);
        refused(address(pool), abi.encodeCall(ClaimPool.setDepositPool, (address(stranger))), ClaimPool.AlreadyConfigured.selector);
    }

    function testOnlyTheDepositPoolFundsThePool() public {
        bytes4 no = ClaimPool.UnauthorizedAccess.selector;
        refusedFor(stranger, address(pool), abi.encodeCall(ClaimPool.receiveFunds, (address(usdc), 1e6, 1e6)), no);
        refusedFor(stranger, address(pool), abi.encodeCall(ClaimPool.receiveFundsETH, (0, 0)), no);
        refused(address(pool), abi.encodeWithSelector(ClaimPool.receiveFundsETH.selector, 1 ether, 1 ether), ClaimPool.InvalidAmount.selector);
    }

    /// The controller replaces the operator. The old key loses the role and
    /// the new one gains it; the new operator gains no power to administer.
    function testTheControllerRotatesTheOperator() public {
        pool.changeOperator(address(stranger));
        refused(
            address(pool),
            abi.encodeCall(ClaimPool.processRedemption, (address(recipient), address(usdc), 1e6, keccak256("old"))),
            ClaimPool.UnauthorizedAccess.selector
        );
        (bool ok,) = stranger.run(address(pool),
            abi.encodeCall(ClaimPool.processRedemption, (address(recipient), address(usdc), 1e6, keccak256("new"))));
        require(ok && usdc.balanceOf(address(recipient)) == 1e6, "the new operator could not redeem");
        refusedFor(stranger, address(pool), abi.encodeCall(ClaimPool.changeOperator, (address(recipient))),
            ClaimPool.UnauthorizedAccess.selector);
        pool.changeOperator(address(this));
        pool.processRedemption(address(recipient), address(usdc), 1e6, keccak256("back"));
    }
}
