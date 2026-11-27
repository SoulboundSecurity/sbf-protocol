// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.19;

import "../src/SoulBoundDeployer.sol";

/// @notice The cheatcodes these tests use, declared here so the suite needs no library.
interface Vm {
    struct Log {
        bytes32[] topics;
        bytes data;
        address emitter;
    }

    function addr(uint256 privateKey) external returns (address);
    function sign(uint256 privateKey, bytes32 digest) external returns (uint8 v, bytes32 r, bytes32 s);
    function prank(address caller) external;
    function startPrank(address caller) external;
    function stopPrank() external;
    function deal(address who, uint256 balance) external;
    function recordLogs() external;
    function getRecordedLogs() external returns (Log[] memory);
}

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

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// @notice Any other party: an address that holds no role unless a test gives it one.
contract Actor {
    function run(address to, bytes calldata data) external payable returns (bool ok, bytes4 why) {
        bytes memory reason;
        (ok, reason) = to.call{ value: msg.value }(data);
        if (!ok && reason.length >= 4) why = bytes4(reason);
    }

    receive() external payable { }
}

/// @notice Shared by every test contract. No test library: a failed require fails the test.
abstract contract Harness {
    Vm internal constant vm = Vm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);
    address internal constant ETH = address(0);
    bytes32 internal constant EULA = keccak256("terms");
    string internal constant CHARITABLE_PURPOSE =
        "I attest this withdrawal is for charitable, donation, or personal gift purposes";

    /// The call, made by this contract, must revert with exactly this error.
    function refused(address to, bytes memory data, bytes4 why) internal {
        (bool ok, bytes memory reason) = to.call(data);
        require(!ok, "the call went through");
        require(reason.length >= 4 && bytes4(reason) == why, "refused, but not for the expected reason");
    }

    /// The call, made by someone else, must revert with exactly this error.
    function refusedFor(Actor who, address to, bytes memory data, bytes4 why) internal {
        (bool ok, bytes4 reason) = who.run(to, data);
        require(!ok, "the call went through for someone it should refuse");
        require(reason == why, "refused, but not for the expected reason");
    }

    /// A member's signed purpose attestation for one code.
    function attest(SoulBoundToken sbt, DepositPool deposit, uint256 key, address token, uint256 amount)
        internal
        returns (bytes memory)
    {
        return attestAs(sbt, deposit, key, vm.addr(key), token, amount);
    }

    /// The same attestation for `member`, signed by whoever holds `key`.
    function attestAs(SoulBoundToken sbt, DepositPool deposit, uint256 key, address member, address token, uint256 amount)
        internal
        returns (bytes memory)
    {
        (, uint256 nonce) = sbt.getAccountData(member);
        bytes32 structHash = keccak256(
            abi.encode(
                deposit.getAttestationTypehash(),
                member,
                token,
                amount,
                uint8(DepositPool.FeeTier.CHARITABLE),
                nonce,
                keccak256(bytes(CHARITABLE_PURPOSE))
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", deposit.getDomainSeparator(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }
}
