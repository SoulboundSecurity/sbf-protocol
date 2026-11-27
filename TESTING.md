# SBF Protocol: Tests

Two things are described here, and they are not the same. The tests in this
repository are published, and anyone can run them. The reference platform's
internal suite is not published; what follows about it is a description, not
something this repository can show.

## Tests in this repository

41 tests, with no test library: a failed `require` fails the test, and
`test/Harness.sol` declares the few cheatcodes they use. Run `forge test`.

`test/ClaimPool.t.sol` (17)

- Redemption: pays once and only once; ETH; the redemption balance is the
  ceiling and the gas fund is not part of it; never paid to the zero address
  or to a pool.
- Batch: pays the good items and skips the bad ones without reverting,
  leaving a skipped item's hash unused; bounded in size and shape.
- Gas fund: sent to an approved recipient; ETH; the gas fund is the ceiling
  however much the pool holds; only approved recipients are reachable; a
  pool token approved as a recipient only receives a transfer; a deployment
  with no gas fee is funded by deposit.
- Who may do what: only the operator redeems; only the gas manager spends or
  tops up; only the controller administers; only the DepositPool funds the
  pool; the controller rotates the operator, and the new operator gains no
  power to administer.

`test/DepositPool.t.sol` (15)

- A code splits into face value, gas fee and protocol fee, in ETH and in a
  token; an attestation works once and only for its signer.
- `maxTotal`: a fee raised between the quote and the call is refused; a
  member who accepts the higher fee can still generate; the view agrees with
  the call at a rounding edge.
- The gas fee as a deployment's choice: none, a custom rate, and the cap.
- Withdrawal: the whole balance with no fee; still works after a token is
  taken off the list.
- Who may do what: only members deposit, generate and withdraw; only the
  controller administers; the controller's powers are bounded; a treasury is
  never a pool.

`test/SoulBoundToken.t.sol` (5)

- Nobody joins before terms are set or with the wrong terms; one identity
  per address, derived on chain; a member updates only their own commitment;
  only the DepositPool advances a nonce; only the controller administers.

`test/SoulBoundDeployer.t.sol` (4)

- A deployed system is linked and in the caller's hands, and the event names
  exactly the tokens that were listed; a factory deploys once; a missing
  role or missing terms stops the deployment; the one-shot deployment hands
  control straight to the named controller.

## The reference platform's internal suite (not published)

78 forge unit tests and 24 live chain smoke tests, run against a local
anvil. The counts and the lists below describe that suite as it stood
before the changes listed under Pending at the end of this file. They are
not evidence a reader of this repository can check.

### Forge Unit Tests (78 tests)

### SoulBoundDeployer
- Atomic deployment of full system (SBT + DepositPool + ClaimPool)
- Role handoff verification (controller roles to the deploying account; operator set from the parameter)
- Token whitelisting during deploy
- Revert: deploy twice, zero treasury, zero EULA hash

### SoulBoundToken
- SBT minting with EULA acceptance gate
- Stored data integrity (account ID, ZKP commitment, nonce, timestamp, EULA hash)
- ZKP commitment updates
- Nonce increment per OTU generation
- Revert: double mint, zero account ID, wrong EULA, EULA not set, zero EULA hash
- Revert: non-controller sets EULA, deposit pool, transfers controller
- Revert: deposit pool set twice, non-deposit-pool increments nonce
- Revert: getAccountData / updateZKP for non-holders, zero-address constructor

### DepositPool
- ETH deposits (SBT-gated)
- ERC-20 deposits: USDC (6 decimals), USDT (6 decimals), WBTC (8 decimals)
- OTU generation with EIP-712 attestation (ETH + USDC + WBTC)
- Fee distribution: 1% protocol → treasury, 0.25% gas → ClaimPool
- Nonce increment per OTU (replay prevention)
- Fee cap enforcement (max 5% / 500 bps)
- Emergency withdrawal per token type (ETH + USDC + WBTC)
- Emergency withdrawal works after token delisted
- Revert: deposit without SBT, unsupported token, zero amount, ETH via deposit()
- Revert: OTU without SBT, unconfigured, insufficient balance, commercial disabled
- Revert: invalid attestation signature, replayed nonce
- Revert: non-controller admin functions, claimPool set twice, remove ETH, fees above cap
- Revert: emergency withdraw without SBT, zero balance

### ClaimPool
- Single redemption (ETH + USDC) with balance verification
- Batch redemption (ETH) with per-recipient verification
- Double-spend prevention (redemption hash burned)
- Gas fund deposit via depositGasFundETH()
- Gas fund deposit via receive() from gasManager
- Revert: non-operator redemption, zero amount, insufficient balance, zero address
- Revert: batch empty array, mismatched arrays, exceeds max batch size
- Revert: non-gasManager deposit, zero value deposit
- Revert: random address sending ETH via receive()
- Revert: non-gasManager useGasFund, insufficient gas fund balance
- Revert: non-operator admin functions, depositPool set twice
- Revert: non-depositPool receiveFunds/receiveFundsETH, mismatched ETH value

## Live Chain Smoke Test (24 tests)

Executed as real transactions against a fresh anvil deployment with randomised
deployer wallet (different contract addresses every run). Verifies the full
deposit-to-redemption cycle with actual tx hashes and gas metering.

1. Contract verification (5 tests)
2. SBT minting with EULA acceptance (4 tests)
3. ETH deposit — SBT-gated (2 tests)
4. OTU generation with EIP-712 attestation + fee split verification (7 tests)
5. Operator redemption + double-spend prevention (3 tests)
6. Gas fund deposit by gasManager (2 tests)
7. Emergency withdrawal (2 tests)

<img width="418" height="857" alt="Screenshot 2026-03-26 at 16 34 16" src="https://github.com/user-attachments/assets/934e6193-b908-4807-9f56-c0c54b62e62d" />

## Contributing Tests

We do not publish our internal test suite but welcome community-contributed
tests under the terms outlined in [CLA.md](CLA.md). Contributions should
follow the existing contract conventions: forge-std, custom errors for all
revert cases, happy path + revert + edge case coverage per function.

## Pending — v1.0 Role Administration Revision

The ClaimPool controller-role revision (see
[`audits/2026-10-11-internal-role-administration.md`](audits/2026-10-11-internal-role-administration.md))
adds the following cases to the internal suite before the counts above are
current again:

- Revert: non-controller calls `changeOperator`, `setGasManager`,
  `setApprovedTarget`, `setDepositPool` (4 tests)
- Controller rotates operator; old operator loses redemption authority,
  new operator gains it (1 test)
- `deploySystem` role end state: controllers on all three contracts to
  `msg.sender`, ClaimPool operator set to the `_operator` parameter (1 test)

Cases in the lists above that no longer describe the source, to be revised
in the internal suite with the same revision:

- "zero account ID" and "account ID" as stored data: the identifier is
  derived on chain at mint and is not a parameter.
- USDT deposits: USDT is not a launch token.
- ClaimPool "non-operator admin functions": administration is gated by the
  controller.
- Gas fund cases: `useGasFund` is a plain transfer to an approved recipient
  and `useGasFundApprove` no longer exists.
- Fee distribution "0.25% gas": the gas fee is set at deployment.
