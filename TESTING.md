# SBF Protocol: Tests

Two things are described here, and they are not the same. The tests in this
repository are published, and anyone can run them. The reference platform's
internal suite is not published; what follows about it is a description, not
something this repository can show.

## Tests in this repository

77 tests, with no test library: a failed `require` fails the test, and
`test/Harness.sol` declares the few cheatcodes they use. Run `forge test`.
They run on every push and pull request
([`.github/workflows/test.yml`](.github/workflows/test.yml)), on a pinned
Foundry version.

They test the contracts: that value moves only where it should, that each
role can do its own work and nobody else's, that bad input is refused, and
that a deployment comes out as asked.

`test/ClaimPool.t.sol` (24)

- Redemption: pays once and only once; ETH; the redemption balance is the
  ceiling and the gas fund is not part of it; never paid to the zero address
  or to a pool; a redemption that cannot be delivered leaves the hash unused
  and pays later.
- Batch: pays the good items and skips the bad ones without reverting,
  leaving a skipped item's hash unused. A recipient the token refuses, or
  one that refuses ETH, is skipped the same way and paid later. A hash
  repeated inside a batch is paid once. A batch cannot reach past the
  redemption balance into the gas fund. Bounded in size and shape.
- Ordering: books are settled before a recipient's code runs, so an operator
  that re-enters while being paid, through either path, is paid once.
- Gas fund: sent to an approved recipient; ETH; the gas fund is the ceiling
  however much the pool holds; only approved recipients are reachable; a
  pool token approved as a recipient only receives a transfer; a deployment
  with no gas fee is funded by deposit.
- Settlement events: each comes from the pool and states the recipient,
  token, amount and hash; a skipped item emits nothing; the batch summary
  counts paid items only.
- Who may do what, with every role in different hands: each role-gated call
  is refused for every other role, for a stranger and for the former
  holder; each role does its own work; the operator and the gas manager
  rotate at once, and the controller role moves only when the nominee
  accepts it; no role goes to the zero address; plain ETH is taken from the
  gas manager only.

`test/DepositPool.t.sol` (30)

- A code splits into face value, gas fee and protocol fee, in ETH and in a
  token. For any amount and any fee a controller can set (fuzzed), the
  quote, the view and the call agree to the last unit and both pools hold
  exactly what their books say afterwards.
- Signatures: an attestation works once and only for its signer; 65 bytes,
  low-s, v of 27 or 28; bound to one amount, one token, one tier and one
  deployment; signed under the deployment's own name.
- `maxTotal`: a fee raised between the quote and the call is refused; a
  member who accepts the higher fee can still generate.
- Fees as a deployment's choice: no gas fee, a custom rate, the cap; the
  commercial tier once enabled; no protocol fee, in which case nothing is
  sent to the treasury.
- What is refused at the door: a deposit or a code of nothing; ETH through
  the token path; plain ETH; an unlisted or delisted token; a code without
  the balance to cover its fees; any code before the system is wired.
- Withdrawal: the whole balance with no fee; after a token is taken off the
  list; from an unwired pool; when the treasury refuses fees. A member that
  re-enters while withdrawing gets its own balance once.
- Wiring and administration: only members deposit, generate and withdraw;
  only the controller administers, within bounds; the treasury and the
  ClaimPool are never each other or a pool; a relisted token is listed
  once; the controller role moves only when the nominee accepts it, and a
  nomination made in error is replaced.

`test/SoulBoundToken.t.sol` (10)

- Nobody joins before terms are set or with the wrong terms; new terms gate
  new members, and an existing member accepts them when they choose; one
  identity per address, derived on chain and
  namespaced by the deployment's salt; a member sets and clears only their
  own commitment; only the DepositPool advances a nonce; only the
  controller administers, and the role moves on acceptance; nothing is set
  to the zero address, to no terms or to no salt.

`test/SoulBoundDeployer.t.sol` (8)

- A deployed system is linked and offered to the caller, who takes it by
  accepting; a factory deploys once; a missing role or missing terms stops
  the deployment; the one-shot deployment offers control to the named
  controller and to nobody else; the deployer's
  salt namespaces its members' identifiers; everything deployed fits the
  chain's size limits.
- The deploy script, run with its environment set, builds what the
  environment asks for. `Verify` refuses that system until the controller
  has accepted its roles, accepts it afterwards, and refuses one that is
  not it.

`test/Invariants.t.sol` (5)

- One full lifecycle, start to finish.
- Random sequences of everything the parties can do, 64 runs of 128 actions
  each. After every action: the DepositPool holds exactly what its members
  are owed; the ClaimPool holds exactly its redemption balance plus its gas
  fund; every unit is in a wallet, a pool, the treasury or a recipient's
  hands; recipients hold exactly what was redeemed.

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
follow the conventions of the published tests: no test library (use
`test/Harness.sol`), each refusal checked against the exact custom error,
and happy path, revert and edge case coverage per function.

## Where the internal suite is behind this source

The lists above describe the reference platform's internal suite as it was
written for the contracts it runs on. This source has moved on since: the
role administration revision (see
[`audits/2026-10-11-internal-role-administration.md`](audits/2026-10-11-internal-role-administration.md))
and 1.1. The published tests at the top of this document are the tests for
this source and cover every case below; the internal lists are kept as a
description, not as a count that still holds.

Cases in the internal lists that no longer describe the source:

- "zero account ID" and "account ID" as stored data: the identifier is
  derived on chain at mint and is not a parameter. Its salt is set at
  deployment.
- USDT deposits: USDT is not a launch token.
- ClaimPool "non-operator admin functions": administration is gated by the
  controller, on all three contracts.
- Gas fund cases: `useGasFund` is a plain transfer to an approved recipient
  and `useGasFundApprove` no longer exists.
- Fee distribution "0.25% gas": the gas fee is set at deployment, and so is
  the name members sign under.
- Batch cases: a batch also skips a payout that is refused.
- Role handoff "to the deploying account": the caller of `deploySystem` is
  nominated controller and takes each role by accepting it.
