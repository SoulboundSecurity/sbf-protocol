// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.19;

import "../src/ClaimPool.sol";

/// @notice A plain exact-transfer ERC-20, as the pools expect.
contract TestToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }
}

/// @notice A recipient of the gas fund: an operator wallet, a swap desk, a member being subsidised.
contract Recipient {
    receive() external payable { }
}

/// @notice Someone who is not the gas manager.
contract Stranger {
    function send(address payable pool) external payable returns (bool ok) {
        (ok,) = pool.call{ value: msg.value }("");
    }
}

/// @notice The gas manager's whole reach: send the gas fund to approved
///         recipients, and top it up with ETH. No test library: a failed
///         require fails the test. This contract is the pool's controller,
///         operator, gas manager and, standing in for the DepositPool, its
///         source of funds.
contract ClaimPoolGasFundTest {
    address private constant ETH = address(0);
    ClaimPool private pool;
    TestToken private usdc;
    TestToken private dai;
    Recipient private recipient;

    function setUp() public {
        pool = new ClaimPool();
        usdc = new TestToken();
        dai = new TestToken();
        recipient = new Recipient();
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

    function _refused(bytes memory call_, bytes4 why) private {
        (bool ok, bytes memory reason) = address(pool).call(call_);
        require(!ok && bytes4(reason) == why, "the call was not refused as expected");
    }

    function testTheRakeIsSentToAnApprovedRecipient() public {
        pool.useGasFund(address(usdc), 40e6, address(recipient), "swap to ETH");
        require(usdc.balanceOf(address(recipient)) == 40e6, "the rake did not arrive");
        require(pool.gasFundBalance(address(usdc)) == 60e6, "the gas fund is wrong");
        require(pool.redemptionBalance(address(usdc)) == 1_000e6, "redemption funds moved");
        require(usdc.balanceOf(address(pool)) == 1_060e6, "the pool's holdings are wrong");
    }

    function testEthFromTheGasFundPaysARecipient() public {
        pool.useGasFund(ETH, 0.4 ether, address(recipient), "operator gas");
        require(address(recipient).balance == 0.4 ether, "the ETH did not arrive");
        require(pool.gasFundBalance(ETH) == 0.6 ether, "the gas fund is wrong");
        require(pool.redemptionBalance(ETH) == 9 ether, "redemption funds moved");
    }

    function testTheGasFundIsTheCeilingHoweverMuchThePoolHolds() public {
        _refused(
            abi.encodeCall(ClaimPool.useGasFund, (address(usdc), 100e6 + 1, address(recipient), "x")),
            ClaimPool.InsufficientBalance.selector
        );
        _refused(
            abi.encodeCall(ClaimPool.useGasFund, (ETH, 1 ether + 1, address(recipient), "x")),
            ClaimPool.InsufficientBalance.selector
        );
        require(usdc.balanceOf(address(pool)) == 1_100e6 && address(pool).balance == 10 ether, "funds moved");
    }

    function testOnlyApprovedRecipientsAreReachable() public {
        Recipient other = new Recipient();
        _refused(
            abi.encodeCall(ClaimPool.useGasFund, (address(usdc), 1e6, address(other), "x")),
            ClaimPool.TargetNotWhitelisted.selector
        );
        pool.setApprovedTarget(address(recipient), false);
        _refused(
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
        require(pool.redemptionBalance(address(usdc)) == 1_000e6, "redemption funds moved");
    }

    /// A deployment that takes no rake still funds its operations: the gas
    /// manager deposits ETH and sends it where it is needed.
    function testADeploymentWithNoRakeIsFundedByDeposit() public {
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

    function testOnlyTheGasManagerSpendsOrTopsUp() public {
        Stranger stranger = new Stranger();
        require(!stranger.send{ value: 1 ether }(payable(address(pool))), "ETH from a stranger was accepted");
        pool.setGasManager(address(stranger));
        _refused(
            abi.encodeCall(ClaimPool.useGasFund, (address(usdc), 1e6, address(recipient), "x")),
            ClaimPool.UnauthorizedAccess.selector
        );
        _refused(abi.encodeCall(ClaimPool.depositGasFundETH, ()), ClaimPool.UnauthorizedAccess.selector);
    }
}
