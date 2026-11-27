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
    function setEnv(string calldata name, string calldata value) external;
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

/// @notice A token whose issuer can block an address, as the large
///         stablecoins can. A transfer to a blocked address reverts, or
///         returns false when the token is set to fail quietly.
contract BlockingToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => bool) public blocked;
    bool public quiet;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function setBlocked(address who, bool on) external {
        blocked[who] = on;
    }

    function failQuietly(bool on) external {
        quiet = on;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        if (blocked[to]) {
            if (quiet) return false;
            revert("blocked");
        }
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// @notice An address that refuses ETH.
contract Refuser {
    receive() external payable {
        revert("refused");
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
    string internal constant DOMAIN = "Test Deployment";
    bytes32 internal constant SALT = keccak256("a deployment's salt");
    string internal constant CHARITABLE_PURPOSE =
        "I attest this transfer is for charitable, donation, or personal gift purposes";
    string internal constant COMMERCIAL_PURPOSE = "I attest this transfer is for commercial or business purposes";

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

    /// This contract was nominated controller of a system; take the three roles.
    function takeControl(address sbt, address depositPool, address claimPool) internal {
        SoulBoundToken(sbt).acceptController();
        DepositPool(depositPool).acceptController();
        ClaimPool(payable(claimPool)).acceptController();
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
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(key, attestationDigest(sbt, deposit, member, token, amount, DepositPool.FeeTier.CHARITABLE));
        return abi.encodePacked(r, s, v);
    }

    /// What a member signs for one code: the EIP-712 digest, at the member's current nonce.
    function attestationDigest(
        SoulBoundToken sbt,
        DepositPool deposit,
        address member,
        address token,
        uint256 amount,
        DepositPool.FeeTier tier
    ) internal view returns (bytes32) {
        (, uint256 nonce) = sbt.getAccountData(member);
        string memory purpose = tier == DepositPool.FeeTier.CHARITABLE ? CHARITABLE_PURPOSE : COMMERCIAL_PURPOSE;
        bytes32 structHash = keccak256(
            abi.encode(
                deposit.getAttestationTypehash(), member, token, amount, uint8(tier), nonce, keccak256(bytes(purpose))
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", deposit.getDomainSeparator(), structHash));
    }

    /// The first log in `logs` that `emitter` wrote under `topic`; fails if there is none.
    function logFrom(Vm.Log[] memory logs, address emitter, bytes32 topic) internal pure returns (Vm.Log memory) {
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == emitter && logs[i].topics[0] == topic) return logs[i];
        }
        revert("the event was not emitted by the expected contract");
    }

    /// How many logs in `logs` `emitter` wrote under `topic`.
    function countFrom(Vm.Log[] memory logs, address emitter, bytes32 topic) internal pure returns (uint256 n) {
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == emitter && logs[i].topics[0] == topic) n++;
        }
    }
}
