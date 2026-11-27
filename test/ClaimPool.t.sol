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

    // ─── Failure and ordering ──────────────────────────────────────────

    /// A single redemption that cannot be delivered reverts whole: the hash
    /// stays unused, nothing is debited, and the same code pays later.
    function testASingleRedemptionThatCannotBeDeliveredLeavesNothingBehind() public {
        Refuser refuser = new Refuser();
        bytes32 hash = keccak256("undeliverable");
        refused(
            address(pool),
            abi.encodeCall(ClaimPool.processRedemption, (address(refuser), ETH, 1 ether, hash)),
            ClaimPool.TransferFailed.selector
        );
        require(!pool.isRedeemed(hash) && pool.redemptionBalance(ETH) == 9 ether, "a refused ETH payout left a mark");

        BlockingToken usdx = new BlockingToken();
        usdx.mint(address(pool), 100e6);
        pool.receiveFunds(address(usdx), 100e6, 0);
        usdx.setBlocked(address(recipient), true);
        usdx.failQuietly(true);
        refused(
            address(pool),
            abi.encodeCall(ClaimPool.processRedemption, (address(recipient), address(usdx), 10e6, hash)),
            ClaimPool.TransferFailed.selector
        );
        require(!pool.isRedeemed(hash) && pool.redemptionBalance(address(usdx)) == 100e6, "a refused token payout left a mark");

        usdx.setBlocked(address(recipient), false);
        pool.processRedemption(address(recipient), address(usdx), 10e6, hash);
        require(usdx.balanceOf(address(recipient)) == 10e6, "the code did not pay once it could be delivered");
    }

    /// Books are settled before a recipient's code runs. An operator that is
    /// also the recipient, and asks again for the same code while it is being
    /// paid, sees the hash already used and is paid once.
    function testAnOperatorThatReEntersWhileBeingPaidIsPaidOnce() public {
        GreedyOperator single = new GreedyOperator(pool);
        pool.changeOperator(address(single));
        single.redeem(1 ether, keccak256("single"));
        require(single.asked() && !single.paidAgain(), "the same code paid twice through a single redemption");
        require(single.sawHashMarked() && single.sawBalance() == 8 ether, "the books were not settled before the payout");
        require(address(single).balance == 1 ether && pool.redemptionBalance(ETH) == 8 ether, "the totals are wrong");

        GreedyOperator batch = new GreedyOperator(pool);
        pool.changeOperator(address(batch));
        batch.redeemInABatch(1 ether, keccak256("batch"));
        require(batch.asked() && !batch.paidAgain(), "the same code paid twice through a batch");
        require(batch.sawHashMarked() && batch.sawBalance() == 7 ether, "the books were not settled before the payout");
        require(address(batch).balance == 1 ether && pool.redemptionBalance(ETH) == 7 ether, "the totals are wrong");
    }

    function testAHashRepeatedInsideABatchIsPaidOnce() public {
        address[] memory to = new address[](2);
        uint256[] memory amounts = new uint256[](2);
        bytes32[] memory hashes = new bytes32[](2);
        (to[0], amounts[0], hashes[0]) = (address(recipient), 100e6, keccak256("twice"));
        (to[1], amounts[1], hashes[1]) = (address(recipient), 100e6, keccak256("twice"));
        pool.batchProcessRedemptions(to, address(usdc), amounts, hashes);
        require(usdc.balanceOf(address(recipient)) == 100e6, "one code paid twice inside a batch");
        require(pool.redemptionBalance(address(usdc)) == 900e6, "the redemption balance is wrong");
    }

    /// A batch is held to the redemption balance as a whole, so it cannot
    /// reach the gas fund however much the pool holds.
    function testABatchCannotReachPastTheRedemptionBalanceIntoTheGasFund() public {
        address[] memory to = new address[](2);
        uint256[] memory amounts = new uint256[](2);
        bytes32[] memory hashes = new bytes32[](2);
        (to[0], amounts[0], hashes[0]) = (address(recipient), 600e6, keccak256("a"));
        (to[1], amounts[1], hashes[1]) = (address(recipient), 400e6 + 1, keccak256("b"));
        refused(
            address(pool),
            abi.encodeCall(ClaimPool.batchProcessRedemptions, (to, address(usdc), amounts, hashes)),
            ClaimPool.InsufficientBalance.selector
        );
        require(usdc.balanceOf(address(pool)) == 1_100e6 && !pool.isRedeemed(hashes[0]), "a refused batch left a mark");
    }

    // ─── What the pool records ─────────────────────────────────────────

    /// Settlement is read from these events. Each must come from the pool
    /// and say exactly what was paid, and a skipped item must emit nothing.
    function testSettlementEventsSayExactlyWhatWasPaid() public {
        bytes32 redeemed = keccak256("Redeemed(address,address,uint256,bytes32,uint256)");
        bytes32 batchRedeemed = keccak256("BatchRedeemed(address,uint256,uint256)");
        bytes32 first = keccak256("first");

        vm.recordLogs();
        pool.processRedemption(address(recipient), address(usdc), 250e6, first);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        require(logs.length == 1, "a single redemption wrote something other than its one event");
        Vm.Log memory log = logFrom(logs, address(pool), redeemed);
        require(log.topics.length == 4, "the event does not index recipient, token and hash");
        require(log.topics[1] == bytes32(uint256(uint160(address(recipient)))), "the event names another recipient");
        require(log.topics[2] == bytes32(uint256(uint160(address(usdc)))), "the event names another token");
        require(log.topics[3] == first, "the event names another hash");
        (uint256 amount, uint256 at) = abi.decode(log.data, (uint256, uint256));
        require(amount == 250e6 && at == block.timestamp, "the event states another amount or time");

        address[] memory to = new address[](3);
        uint256[] memory amounts = new uint256[](3);
        bytes32[] memory hashes = new bytes32[](3);
        (to[0], amounts[0], hashes[0]) = (address(recipient), 100e6, keccak256("a"));
        (to[1], amounts[1], hashes[1]) = (address(recipient), 50e6, first);
        (to[2], amounts[2], hashes[2]) = (address(stranger), 200e6, keccak256("c"));
        vm.recordLogs();
        pool.batchProcessRedemptions(to, address(usdc), amounts, hashes);
        logs = vm.getRecordedLogs();
        require(logs.length == 3 && countFrom(logs, address(pool), redeemed) == 2, "a batch did not write one event per paid item");
        for (uint256 i = 0; i < logs.length; i++) {
            require(logs[i].topics[0] != redeemed || logs[i].topics[3] != first, "a skipped item emitted an event");
        }
        log = logFrom(logs, address(pool), batchRedeemed);
        (uint256 count, uint256 total) = abi.decode(log.data, (uint256, uint256));
        require(log.topics[1] == bytes32(uint256(uint160(address(usdc)))) && count == 2 && total == 300e6,
            "the batch summary does not match what was paid");
    }

    /// A batch in which every item is skipped succeeds, pays nothing and says so.
    function testABatchOfNothingButSkippedItemsPaysNothing() public {
        address[] memory to = new address[](2);
        uint256[] memory amounts = new uint256[](2);
        bytes32[] memory hashes = new bytes32[](2);
        (to[0], amounts[0], hashes[0]) = (address(0), 5e6, keccak256("a"));
        (to[1], amounts[1], hashes[1]) = (address(recipient), 0, keccak256("b"));
        vm.recordLogs();
        pool.batchProcessRedemptions(to, address(usdc), amounts, hashes);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        require(logs.length == 1, "a batch that paid nothing wrote a payment event");
        (uint256 count, uint256 total) =
            abi.decode(logFrom(logs, address(pool), keccak256("BatchRedeemed(address,uint256,uint256)")).data, (uint256, uint256));
        require(count == 0 && total == 0, "the batch summary claims a payment");
        require(usdc.balanceOf(address(pool)) == 1_100e6 && pool.totalRedemptions() == 0, "something moved");
    }

    function testGasFundEventsNameTheRecipientAndTheAmount() public {
        vm.recordLogs();
        pool.useGasFund(address(usdc), 40e6, address(recipient), "swap to ETH");
        pool.depositGasFundETH{ value: 1 ether }();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        Vm.Log memory used = logFrom(logs, address(pool), keccak256("GasFundUsed(address,address,uint256,string)"));
        require(used.topics[1] == bytes32(uint256(uint160(address(usdc)))), "the event names another token");
        require(used.topics[2] == bytes32(uint256(uint160(address(recipient)))), "the event names another recipient");
        (uint256 amount, string memory purpose) = abi.decode(used.data, (uint256, string));
        require(amount == 40e6 && keccak256(bytes(purpose)) == keccak256("swap to ETH"), "the event states another amount or purpose");
        Vm.Log memory topUp = logFrom(logs, address(pool), keccak256("GasFundDeposited(address,uint256)"));
        require(topUp.topics[1] == bytes32(uint256(uint160(address(this)))) && abi.decode(topUp.data, (uint256)) == 1 ether,
            "the top-up event is wrong");
    }

    function testTheCountersFollowWhatWasPaid() public {
        pool.processRedemption(address(recipient), address(usdc), 250e6, keccak256("one"));
        address[] memory to = new address[](2);
        uint256[] memory amounts = new uint256[](2);
        bytes32[] memory hashes = new bytes32[](2);
        (to[0], amounts[0], hashes[0]) = (address(recipient), 100e6, keccak256("two"));
        (to[1], amounts[1], hashes[1]) = (address(recipient), 50e6, keccak256("three"));
        pool.batchProcessRedemptions(to, address(usdc), amounts, hashes);
        pool.useGasFund(address(usdc), 40e6, address(recipient), "x");

        require(pool.totalRedemptions() == 3 && pool.totalRedeemed(address(usdc)) == 400e6, "the redemption counters are wrong");
        require(pool.totalGasFeesCollected(address(usdc)) == 100e6, "spending the gas fund changed what was collected");
        (uint256 held, uint256 forRedemptions, uint256 forGas, uint256 collected) = pool.getPoolStats(address(usdc));
        require(held == 660e6 && forRedemptions == 600e6 && forGas == 60e6 && collected == 100e6, "the pool's own summary is wrong");
        require(held == forRedemptions + forGas, "the pool holds something other than what its books say");
    }
}

/// @notice An operator that is also the recipient and, while it is being
///         paid, asks to be paid again for the same code.
contract GreedyOperator {
    ClaimPool private immutable pool;
    uint256 private amount;
    bytes32 private hash;
    bool public asked;
    bool public paidAgain;
    bool public sawHashMarked;
    uint256 public sawBalance;

    constructor(ClaimPool _pool) {
        pool = _pool;
    }

    function redeem(uint256 _amount, bytes32 _hash) external {
        (amount, hash) = (_amount, _hash);
        pool.processRedemption(address(this), address(0), _amount, _hash);
    }

    function redeemInABatch(uint256 _amount, bytes32 _hash) external {
        (amount, hash) = (_amount, _hash);
        address[] memory to = new address[](1);
        uint256[] memory amounts = new uint256[](1);
        bytes32[] memory hashes = new bytes32[](1);
        (to[0], amounts[0], hashes[0]) = (address(this), _amount, _hash);
        pool.batchProcessRedemptions(to, address(0), amounts, hashes);
    }

    receive() external payable {
        if (asked) return;
        asked = true;
        sawHashMarked = pool.isRedeemed(hash);
        sawBalance = pool.redemptionBalance(address(0));
        (paidAgain,) =
            address(pool).call(abi.encodeCall(ClaimPool.processRedemption, (address(this), address(0), amount, hash)));
    }
}

/// @notice ClaimPool with every role in different hands, as a deployment
///         has them. This contract held every role at construction and has
///         handed each one on, so it stands for a former holder.
contract ClaimPoolRolesTest is Harness {
    ClaimPool private pool;
    TestToken private usdc;
    Actor private operator;
    Actor private gasManager;
    Actor private controller;
    Actor private source;
    Actor private recipient;
    Actor private stranger;

    function setUp() public {
        pool = new ClaimPool();
        usdc = new TestToken();
        operator = new Actor();
        gasManager = new Actor();
        controller = new Actor();
        source = new Actor();
        recipient = new Actor();
        stranger = new Actor();
        pool.setDepositPool(address(source));
        pool.setGasManager(address(gasManager));
        pool.setApprovedTarget(address(recipient), true);
        pool.changeOperator(address(operator));
        pool.transferController(address(controller));
        usdc.mint(address(pool), 1_100e6);
        _does(source, 0, abi.encodeCall(ClaimPool.receiveFunds, (address(usdc), 1_000e6, 100e6)));
    }

    function _does(Actor who, uint256 value, bytes memory data) private {
        (bool ok,) = who.run{ value: value }(address(pool), data);
        require(ok, "a role holder was refused its own work");
    }

    function _redeem(bytes32 hash) private view returns (bytes memory) {
        return abi.encodeCall(ClaimPool.processRedemption, (address(recipient), address(usdc), 1e6, hash));
    }

    /// Every call here would succeed for the role that owns it. Each must be
    /// refused for every other role, for a stranger and for the former holder.
    function testNoRoleCanDoAnothersWork() public {
        address[] memory to = new address[](1);
        uint256[] memory amounts = new uint256[](1);
        bytes32[] memory hashes = new bytes32[](1);
        (to[0], amounts[0], hashes[0]) = (address(recipient), 1e6, keccak256("batch"));

        bytes[][4] memory work;
        work[0] = new bytes[](2);
        work[0][0] = _redeem(keccak256("single"));
        work[0][1] = abi.encodeCall(ClaimPool.batchProcessRedemptions, (to, address(usdc), amounts, hashes));
        work[1] = new bytes[](2);
        work[1][0] = abi.encodeCall(ClaimPool.useGasFund, (address(usdc), 1e6, address(recipient), "x"));
        work[1][1] = abi.encodeCall(ClaimPool.depositGasFundETH, ());
        work[2] = new bytes[](5);
        work[2][0] = abi.encodeCall(ClaimPool.changeOperator, (address(stranger)));
        work[2][1] = abi.encodeCall(ClaimPool.setGasManager, (address(stranger)));
        work[2][2] = abi.encodeCall(ClaimPool.setApprovedTarget, (address(stranger), true));
        work[2][3] = abi.encodeCall(ClaimPool.transferController, (address(stranger)));
        work[2][4] = abi.encodeCall(ClaimPool.setDepositPool, (address(stranger)));
        work[3] = new bytes[](2);
        work[3][0] = abi.encodeCall(ClaimPool.receiveFunds, (address(usdc), 1e6, 1e6));
        work[3][1] = abi.encodeCall(ClaimPool.receiveFundsETH, (0, 0));

        Actor[5] memory who = [operator, gasManager, controller, source, stranger];
        bytes4 no = ClaimPool.UnauthorizedAccess.selector;
        for (uint256 role = 0; role < 4; role++) {
            for (uint256 call = 0; call < work[role].length; call++) {
                for (uint256 actor = 0; actor < who.length; actor++) {
                    if (actor == role) continue;
                    refusedFor(who[actor], address(pool), work[role][call], no);
                }
                refused(address(pool), work[role][call], no);
            }
        }
        require(usdc.balanceOf(address(pool)) == 1_100e6, "funds moved");
        require(pool.operator() == address(operator) && pool.gasManager() == address(gasManager), "a role moved");
        require(pool.controller() == address(controller) && pool.depositPool() == address(source), "a role moved");
        require(!pool.approvedTargets(address(stranger)), "a recipient was approved by someone other than the controller");
    }

    function testEachRoleDoesItsOwnWork() public {
        _does(operator, 0, _redeem(keccak256("code")));
        require(usdc.balanceOf(address(recipient)) == 1e6, "the operator's redemption did not pay");

        _does(gasManager, 0, abi.encodeCall(ClaimPool.useGasFund, (address(usdc), 40e6, address(recipient), "swap")));
        require(pool.gasFundBalance(address(usdc)) == 60e6, "the gas manager's payment did not leave the gas fund");
        vm.deal(address(this), 3 ether);
        _does(gasManager, 1 ether, abi.encodeCall(ClaimPool.depositGasFundETH, ()));
        _does(gasManager, 2 ether, "");
        require(pool.gasFundBalance(ETH) == 3 ether && address(pool).balance == 3 ether, "the top-ups were not credited");

        _does(controller, 0, abi.encodeCall(ClaimPool.setApprovedTarget, (address(recipient), false)));
        refusedFor(gasManager, address(pool),
            abi.encodeCall(ClaimPool.useGasFund, (address(usdc), 1e6, address(recipient), "x")),
            ClaimPool.TargetNotWhitelisted.selector);
    }

    /// The controller replaces each role, itself included. The old holder
    /// loses the role at once and the new holder has it.
    function testEveryRoleRotatesAndTheOldHolderLosesIt() public {
        bytes4 no = ClaimPool.UnauthorizedAccess.selector;
        Actor next = new Actor();
        bytes memory spend = abi.encodeCall(ClaimPool.useGasFund, (address(usdc), 1e6, address(recipient), "x"));

        _does(controller, 0, abi.encodeCall(ClaimPool.changeOperator, (address(next))));
        refusedFor(operator, address(pool), _redeem(keccak256("old")), no);
        _does(next, 0, _redeem(keccak256("new")));

        _does(controller, 0, abi.encodeCall(ClaimPool.setGasManager, (address(next))));
        refusedFor(gasManager, address(pool), spend, no);
        _does(next, 0, spend);

        bytes memory appoint = abi.encodeCall(ClaimPool.changeOperator, (address(operator)));
        _does(controller, 0, abi.encodeCall(ClaimPool.transferController, (address(next))));
        refusedFor(controller, address(pool), appoint, no);
        _does(next, 0, appoint);
        require(pool.operator() == address(operator), "the new controller's appointment did not take");
    }

    function testNoRoleIsEverGivenToNobody() public {
        bytes4 no = ClaimPool.InvalidAddress.selector;
        refusedFor(controller, address(pool), abi.encodeCall(ClaimPool.changeOperator, (address(0))), no);
        refusedFor(controller, address(pool), abi.encodeCall(ClaimPool.setGasManager, (address(0))), no);
        refusedFor(controller, address(pool), abi.encodeCall(ClaimPool.transferController, (address(0))), no);
        refusedFor(controller, address(pool), abi.encodeCall(ClaimPool.setApprovedTarget, (address(0), true)), no);
        refused(address(new ClaimPool()), abi.encodeCall(ClaimPool.setDepositPool, (address(0))), no);
    }
}
