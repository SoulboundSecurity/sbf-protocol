// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.19;

import "./Harness.sol";

/// @notice Everything a deployment's parties can do, done in any order with
///         any amounts. Each function here is one action by one party, and
///         the fuzzer calls them in random sequences. Inputs are narrowed
///         to what the contracts accept, so a revert is a failure.
contract Parties is Harness {
    address internal constant TREASURY = address(0x7EA5);
    uint256 internal constant ETH_EACH = 100 ether;
    uint256 internal constant USDC_EACH = 1_000_000e6;

    SoulBoundToken public sbt;
    DepositPool public deposit;
    ClaimPool public claim;
    TestToken public usdc;

    uint256[3] private keys = [uint256(0xA11CE), uint256(0xB0B), uint256(0xCA401)];
    address[3] public members;
    address[3] public recipients;
    address public gasRecipient;
    address private refuser;

    uint256 public toppedUp;
    uint256 private hashes;

    /// This contract deploys the system and so is its controller. It names
    /// itself operator and gas manager: the roles are told apart in
    /// ClaimPoolRolesTest; here what matters is what the actions add up to.
    constructor() {
        usdc = new TestToken();
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);
        (address s, address d, address c) =
            new SoulBoundDeployer().deploySystem(TREASURY, address(this), address(this), EULA, 25, DOMAIN, SALT, tokens);
        (sbt, deposit, claim) = (SoulBoundToken(s), DepositPool(payable(d)), ClaimPool(payable(c)));
        takeControl(s, d, c);

        for (uint256 i = 0; i < 3; i++) {
            members[i] = vm.addr(keys[i]);
            recipients[i] = address(new Actor());
            vm.deal(members[i], ETH_EACH);
            usdc.mint(members[i], USDC_EACH);
            vm.startPrank(members[i]);
            sbt.mintSBT(bytes32(0), EULA);
            usdc.approve(address(deposit), type(uint256).max);
            vm.stopPrank();
        }
        gasRecipient = address(new Actor());
        refuser = address(new Refuser());
        claim.setApprovedTarget(gasRecipient, true);
    }

    function _walletOf(address who, bool eth) private view returns (uint256) {
        return eth ? who.balance : usdc.balanceOf(who);
    }

    function memberDeposits(uint256 who, uint256 amount, bool eth) external {
        address member = members[who % 3];
        uint256 has = _walletOf(member, eth);
        if (has == 0) return;
        amount = 1 + (amount % has);
        vm.prank(member);
        if (eth) deposit.depositETH{ value: amount }();
        else deposit.deposit(address(usdc), amount);
    }

    function memberGeneratesACode(uint256 who, uint256 amount, bool eth) external {
        uint256 key = keys[who % 3];
        address member = members[who % 3];
        address token = eth ? ETH : address(usdc);
        uint256 has = deposit.getBalance(member, token);
        if (has == 0) return;
        amount = 1 + (amount % has);
        DepositPool.FeeTier tier = DepositPool.FeeTier.CHARITABLE;
        if (!deposit.canGenerateOTU(member, token, amount, tier)) return;
        (,,, uint256 total) = deposit.calculateFees(amount, tier);
        bytes memory sig = attest(sbt, deposit, key, token, amount);
        vm.prank(member);
        deposit.generateOTU(token, amount, tier, total, sig);
    }

    function memberWithdraws(uint256 who, bool eth) external {
        address member = members[who % 3];
        address token = eth ? ETH : address(usdc);
        if (deposit.getBalance(member, token) == 0) return;
        vm.prank(member);
        deposit.emergencyWithdraw(token);
    }

    function operatorRedeems(uint256 to, uint256 amount, bool eth) external {
        address token = eth ? ETH : address(usdc);
        uint256 available = claim.redemptionBalance(token);
        if (available == 0) return;
        amount = 1 + (amount % available);
        claim.processRedemption(recipients[to % 3], token, amount, keccak256(abi.encode(++hashes)));
    }

    /// Three items: two that pay and one the batch must skip, a pool as
    /// recipient in a token batch and a recipient that refuses ETH in an
    /// ETH batch.
    function operatorRedeemsABatch(uint256 first, uint256 second, bool eth) external {
        address token = eth ? ETH : address(usdc);
        uint256 available = claim.redemptionBalance(token);
        // The batch is held to the redemption balance as a whole, and the item it will skip for a
        // refused payout still counts towards that ceiling, so leave room for it.
        if (available < 3) return;
        first = 1 + (first % ((available - 1) / 2));
        second = 1 + (second % ((available - 1) / 2));
        address[] memory to = new address[](3);
        uint256[] memory amounts = new uint256[](3);
        bytes32[] memory batch = new bytes32[](3);
        (to[0], amounts[0], batch[0]) = (recipients[0], first, keccak256(abi.encode(++hashes)));
        (to[1], amounts[1], batch[1]) = (eth ? refuser : address(claim), 1, keccak256(abi.encode(++hashes)));
        (to[2], amounts[2], batch[2]) = (recipients[1], second, keccak256(abi.encode(++hashes)));
        claim.batchProcessRedemptions(to, token, amounts, batch);
    }

    function gasManagerPays(uint256 amount, bool eth) external {
        address token = eth ? ETH : address(usdc);
        uint256 available = claim.gasFundBalance(token);
        if (available == 0) return;
        amount = 1 + (amount % available);
        claim.useGasFund(token, amount, gasRecipient, "gas");
    }

    function gasManagerTopsUp(uint256 amount, bool plainSend) external {
        amount = 1 + (amount % 1 ether);
        vm.deal(address(this), amount);
        if (plainSend) {
            (bool ok,) = address(claim).call{ value: amount }("");
            require(ok, "the gas manager's top-up was refused");
        } else {
            claim.depositGasFundETH{ value: amount }();
        }
        toppedUp += amount;
    }

    function controllerChangesTheFees(uint256 charitable, uint256 commercial) external {
        deposit.updateFees(charitable % 501, commercial % 501);
    }
}

/// @notice What must hold after any sequence of those actions.
contract InvariantsTest is Harness {
    struct FuzzSelector {
        address addr;
        bytes4[] selectors;
    }

    Parties private parties;
    SoulBoundToken private sbt;
    DepositPool private deposit;
    ClaimPool private claim;
    TestToken private usdc;

    function setUp() public {
        parties = new Parties();
        (sbt, deposit, claim, usdc) = (parties.sbt(), parties.deposit(), parties.claim(), parties.usdc());
    }

    /// The fuzzer acts only through the parties.
    function targetContracts() public view returns (address[] memory targets) {
        targets = new address[](1);
        targets[0] = address(parties);
    }

    function targetSelectors() public view returns (FuzzSelector[] memory targets) {
        bytes4[] memory actions = new bytes4[](8);
        actions[0] = Parties.memberDeposits.selector;
        actions[1] = Parties.memberGeneratesACode.selector;
        actions[2] = Parties.memberWithdraws.selector;
        actions[3] = Parties.operatorRedeems.selector;
        actions[4] = Parties.operatorRedeemsABatch.selector;
        actions[5] = Parties.gasManagerPays.selector;
        actions[6] = Parties.gasManagerTopsUp.selector;
        actions[7] = Parties.controllerChangesTheFees.selector;
        targets = new FuzzSelector[](1);
        targets[0] = FuzzSelector(address(parties), actions);
    }

    function _held(address who, address token) private view returns (uint256) {
        return token == ETH ? who.balance : usdc.balanceOf(who);
    }

    function _across(address[3] memory who, address token) private view returns (uint256 sum) {
        for (uint256 i = 0; i < 3; i++) sum += _held(who[i], token);
    }

    function _members() private view returns (address[3] memory) {
        return [parties.members(0), parties.members(1), parties.members(2)];
    }

    function _recipients() private view returns (address[3] memory) {
        return [parties.recipients(0), parties.recipients(1), parties.recipients(2)];
    }

    /// One full lifecycle, start to finish: deposit, generate a code in ETH
    /// and in a token, redeem singly and in a batch, spend and top up the
    /// gas fund, withdraw, change the fee.
    function testAFullLifecycleLeavesEveryPoolHoldingWhatItsBooksSay() public {
        parties.memberDeposits(0, 10 ether - 1, true);
        parties.memberDeposits(1, 5_000e6 - 1, false);
        parties.memberGeneratesACode(0, 4 ether - 1, true);
        parties.memberGeneratesACode(1, 2_000e6 - 1, false);
        require(deposit.totalOTUsGenerated() == 2 && claim.redemptionBalance(ETH) == 4 ether, "the ETH code was not generated");
        require(claim.redemptionBalance(address(usdc)) == 2_000e6 && claim.gasFundBalance(address(usdc)) == 5e6, "the token code was not generated");
        parties.operatorRedeems(0, 1 ether - 1, true);
        parties.operatorRedeemsABatch(100e6 - 1, 200e6 - 1, false);
        require(claim.totalRedemptions() == 3, "the redemptions did not pay");
        require(usdc.balanceOf(parties.recipients(0)) == 100e6 && usdc.balanceOf(parties.recipients(1)) == 200e6, "the batch did not pay");
        parties.gasManagerPays(5e6 - 1, false);
        parties.gasManagerTopsUp(0.5 ether - 1, true);
        require(usdc.balanceOf(parties.gasRecipient()) == 5e6 && claim.gasFundBalance(ETH) == 0.01 ether + 0.5 ether, "the gas fund did not move");
        parties.memberWithdraws(0, true);
        require(deposit.getBalance(parties.members(0), ETH) == 0, "the withdrawal did not happen");
        parties.controllerChangesTheFees(250, 300);
        require(deposit.charitableFeeBps() == 250, "the fee did not change");
        invariantTheDepositPoolHoldsExactlyWhatItsMembersAreOwed();
        invariantTheClaimPoolHoldsExactlyItsTwoBalances();
        invariantEveryUnitIsAccountedFor();
        invariantRecipientsHoldWhatWasRedeemedAndEachCodeTookOneNonce();
    }

    /// The DepositPool holds exactly what its members are owed, no more and
    /// no less, in each asset.
    function invariantTheDepositPoolHoldsExactlyWhatItsMembersAreOwed() public view {
        address[2] memory tokens = [ETH, address(usdc)];
        address[3] memory members = _members();
        for (uint256 t = 0; t < 2; t++) {
            uint256 owed;
            for (uint256 i = 0; i < 3; i++) owed += deposit.getBalance(members[i], tokens[t]);
            require(deposit.totalDeposited(tokens[t]) == owed, "the pool's total differs from the sum of its members' balances");
            require(_held(address(deposit), tokens[t]) == owed, "the deposit pool holds something other than what its members are owed");
        }
    }

    /// The ClaimPool holds exactly its redemption balance plus its gas fund,
    /// in each asset, so neither can be paid out of the other.
    function invariantTheClaimPoolHoldsExactlyItsTwoBalances() public view {
        address[2] memory tokens = [ETH, address(usdc)];
        for (uint256 t = 0; t < 2; t++) {
            require(
                _held(address(claim), tokens[t]) == claim.redemptionBalance(tokens[t]) + claim.gasFundBalance(tokens[t]),
                "the claim pool holds something other than what its books say"
            );
        }
    }

    /// Nothing is created and nothing is lost: every unit a member started
    /// with, and every unit the gas manager added, is in a wallet, a pool,
    /// the treasury or a recipient's hands.
    function invariantEveryUnitIsAccountedFor() public view {
        address treasury = deposit.protocolTreasury();
        address gasRecipient = parties.gasRecipient();
        uint256 eth = _across(_members(), ETH) + _across(_recipients(), ETH) + address(deposit).balance
            + address(claim).balance + treasury.balance + gasRecipient.balance;
        require(eth == 300 ether + parties.toppedUp(), "ETH was created or lost");
        uint256 tokens = _across(_members(), address(usdc)) + _across(_recipients(), address(usdc))
            + usdc.balanceOf(address(deposit)) + usdc.balanceOf(address(claim)) + usdc.balanceOf(treasury)
            + usdc.balanceOf(gasRecipient);
        require(tokens == 3_000_000e6, "tokens were created or lost");
    }

    /// Recipients hold exactly what the pool says it redeemed, and every
    /// code generated advanced exactly one member's nonce by one.
    function invariantRecipientsHoldWhatWasRedeemedAndEachCodeTookOneNonce() public view {
        address[3] memory members = _members();
        uint256 nonces;
        for (uint256 i = 0; i < 3; i++) {
            (, uint256 nonce) = sbt.getAccountData(members[i]);
            nonces += nonce;
        }
        require(nonces == deposit.totalOTUsGenerated(), "a code was generated without a nonce, or a nonce without a code");
        require(
            _across(_recipients(), ETH) == claim.totalRedeemed(ETH) && _across(_recipients(), address(usdc)) == claim.totalRedeemed(address(usdc)),
            "recipients hold something other than what was redeemed"
        );
    }
}
