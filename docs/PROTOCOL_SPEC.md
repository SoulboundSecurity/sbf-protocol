# SBF Protocol Specification

**Version:** 1.0
**Chain:** Arbitrum One (mainnet), Arbitrum Sepolia (testnet)
**License:** AGPL-3.0

---

## 1. System Overview

SBF Protocol is a deposit/claim pool system gated by non-transferable Soulbound Tokens. It enables privacy-preserving transfers by separating the deposit event (identity-linked) from the redemption event (anonymous). The on-chain layer handles token custody, fee collection, and operator-processed redemptions. OTU code generation and distribution occur entirely off-chain.

### Contract Dependency Graph

```
SoulBoundToken ◄──── DepositPool ────► ClaimPool
     │                    │                 │
     │                    │                 │
  Identity            Inflow +          Outflow +
  + Nonce           Fee Splitting      Redemptions
                        │
                        ▼
                  Protocol Treasury
```

`SoulBoundDeployer` deploys and links all three contracts atomically in a single transaction.

### How a transfer works

A member deposits, then generates a one-time-use code (OTU) for a face
value. The code itself is created and checked off chain; the chain only
holds the money and the rules for releasing it. Whoever is given the code
presents it to the operator, which pays the face value to the address the
recipient chooses.

```mermaid
sequenceDiagram
    autonumber
    participant M as Member with a Soulbound ID
    participant D as DepositPool
    participant T as Protocol treasury
    participant C as ClaimPool
    participant O as Operator, off chain
    participant R as Recipient, any address
    M->>D: deposit
    Note over D: credited to the member, no fee
    M->>D: generateOTU with a signed purpose attestation
    D->>T: protocol fee
    D->>C: face value and gas fee
    Note over C: face value joins the redemption balance, gas fee joins the gas fund
    Note over M,O: the code is made and validated off chain and never appears on chain
    R->>O: presents the code
    O->>C: processRedemption
    C->>R: face value
```

This is hybrid custody. Value sits in immutable contracts, and the
redemption side is released on the word of an off-chain operator, because
only an off-chain service can check a code that must never appear on chain.
The deposit side needs no one's word: a member can take their own balance
back at any time with `emergencyWithdraw`.

### Where the money sits

```mermaid
flowchart LR
    MB["Member balance<br/>DepositPool"] -->|generateOTU| SP{"split"}
    MB -->|"emergencyWithdraw, no fee"| MW["Member's own wallet"]
    SP -->|"protocol fee"| TR["Protocol treasury"]
    SP -->|"face value"| RB["Redemption balance<br/>ClaimPool"]
    SP -->|"gas fee"| GF["Gas fund<br/>ClaimPool"]
    RB -->|"operator pays out"| RC["Recipient"]
    GF -->|"gas manager sends"| AR["Approved recipient"]
    ET["ETH from the gas manager"] -->|depositGasFundETH| GF
```

Three balances, three keys. A member's deposit moves only on that member's
own transaction. The redemption balance moves only on the operator's. The
gas fund moves only on the gas manager's, and only to an address the
controller has approved.

### Who can do what

```mermaid
flowchart TB
    CT["Controller<br/>a multisig"] -->|"appoints and rotates"| OP["Operator"]
    CT -->|"appoints and rotates"| GM["Gas manager"]
    CT -->|"curates"| WL["Gas fund recipient list"]
    CT -->|"sets, within fixed caps"| CF["Fees, token list, treasury, terms"]
    OP -->|"pays redemptions from"| RB["Redemption balance"]
    GM -->|"sends to listed recipients from"| GF["Gas fund"]
    GM -->|"tops up with ETH"| GF
```

The controller administers and never moves funds itself. The operator and
the gas manager move funds and administer nothing. All three are high-trust
keys: section 7 sets out what each can reach, what its compromise costs and
how it should be held.

---

## 2. SoulBoundToken

Non-transferable identity token. One per address. Cannot be burned or transferred.

### State Per Token

| Field | Type | Purpose |
|-------|------|---------|
| `soulboundId` | `bytes32` | Canonical identifier — `keccak256(abi.encodePacked(msg.sender, ACCOUNT_ID_SALT, block.chainid))`. Derived on-chain at mint, not caller-supplied. |
| `zkpCommitment` | `bytes32` | Privado ID ZKP commitment. Updateable by holder. |
| `nonce` | `uint256` | OTU generation counter. Incremented by DepositPool on each `generateOTU`. |
| `mintedAt` | `uint256` | Block timestamp at mint. |
| `eulaHash` | `bytes32` | EULA hash accepted at mint time. |

`ACCOUNT_ID_SALT` is a `private constant` set to `"YOURSALT"` in the upstream
AGPL-3.0 source — **forks SHOULD replace it with a value unique to their
deployment** to prevent cross-deployment identifier collision. The view
function `generateSoulboundId(address)` returns exactly what a fresh mint by
that address would produce (canonical predictor, useful for off-chain dApps).

### Mint Flow

1. Controller sets `currentEulaHash` on the contract.
2. User calls `mintSBT(zkpCommitment, eulaHash)`.
3. Contract verifies: no existing SBT for caller, EULA hash matches current.
4. Contract derives `soulboundId` from `msg.sender + salt + chainid` and stores
   the SBT. The transaction signature constitutes cryptographic EULA acceptance.

The identifier is NOT a caller-supplied parameter. Earlier protocol versions
accepted an arbitrary `bytes32` here, allowing distinct addresses to mint
colliding identifiers — see [audits/2026-05-28-gakarot-disclosure.md](../audits/2026-05-28-gakarot-disclosure.md).

### ZKP Commitment

The `zkpCommitment` field is a placeholder at mint (can be `bytes32(0)`) and is updated post-mint via `updateZKPCommitment()`. Only the SBT holder can update their own commitment. This supports deferred Privado ID verification — mint first, verify later.

### Nonce

Incremented exclusively by DepositPool during OTU generation. Serves as replay prevention for EIP-712 attestation signatures. The nonce value is public but reveals nothing about the OTU itself — only that an OTU was generated.

### Access Control

| Function | Caller |
|----------|--------|
| `mintSBT` | Anyone (one per address) |
| `updateZKPCommitment` | SBT holder only |
| `incrementNonce` | DepositPool contract only |
| `setDepositPool` | Controller (one-time) |
| `setEulaHash` | Controller |
| `transferController` | Controller |

---

## 3. DepositPool

Manages token deposits, OTU generation initiation, fee calculation, and fee distribution.

### Supported Tokens

Native ETH is always supported. ERC-20 tokens are added to a whitelist by the controller. Launch tokens:

| Token | Arbitrum One Address |
|-------|---------------------|
| USDC | `0xaf88d065e77c8cC2239327C5EDb3A432268e5831` |
| DAI  | `0xDA10009cBd5D07dd0CeCc66161FC93D7c9000da1` |
| WBTC | `0x2f2a2543B76A4166549F7aaB2e75Bef0aefC5B0f` |
| ETH | Native |

Whitelist exact-transfer tokens only. Deposits and fund reception credit the
stated amount and do not measure what arrived, which is exact for ETH and
for standard ERC-20s such as the launch tokens above. A fee-on-transfer or
rebasing token, or one that can turn either on later, would leave the pools
holding less than they owe. `addToken` does not check; the controller's
whitelist is the control.

### Deposit

No fees on deposit. SBT required.

- ERC-20: `deposit(token, amount)` — requires prior `approve()`.
- ETH: `depositETH()` — send ETH with the call.

Deposits are tracked per-user per-token in internal accounting. Tokens are held by the DepositPool contract.

### OTU Generation

`generateOTU(token, amount, tier, attestationSig)`

This is the on-chain component of OTU creation. It:

1. Verifies the caller holds an SBT.
2. Reads the caller's current nonce from the SBT contract.
3. Verifies the EIP-712 attestation signature (see §4).
4. Calculates fees on top of the OTU face value.
5. Deducts `amount + protocolFee + gasFee` from the user's balance.
6. Increments the SBT nonce (invalidating the attestation sig for replay).
7. Sends `protocolFee` directly to the protocol treasury.
8. Sends `amount + gasFee` to ClaimPool via `receiveFunds` / `receiveFundsETH`.
9. Emits `OTUGenerated` event.

The contract does not generate, store, or have any knowledge of the OTU code itself.

**Observability.** This is not a mixer. Face values are free-form and
public: the amount is emitted when a code is generated and again when it is
redeemed, so an observer can correlate the two by amount, most easily for a
distinctive one. The contracts do not hide amounts and are not meant to.
Reducing that correlation is the job of whatever runs the protocol. The
reference platform does it topside, with platform-defined denominations and
an observability score shown for each transfer before it is sent.

### Fee Structure

Fees are charged **on top** of the OTU amount. At a 25 bps gas fee, a 100 USDC OTU with charitable tier costs 101.25 USDC from the user's balance.

| Component | Charitable | Commercial | Mutable |
|-----------|-----------|------------|---------|
| Protocol fee | 100 bps (1.00%) | 200 bps (2.00%) | Yes, by controller, max 500 bps |
| Gas fee | set at deployment | set at deployment | No. Chosen once, in the DepositPool constructor, and immutable from then on |

**The gas fee is a deployment's choice.** `GAS_FEE_BPS` is passed to
`deploySystem` and fixed in the DepositPool at construction. It can be any
value from zero to `MAX_GAS_FEE_BPS` (500 bps). What suits depends on the
chain's gas costs and on how the deployment pays for its operation: the
reference deployment uses 25 bps; a deployment that charges its members no
gas fee sets zero and funds its gas fund directly (section 5). Nobody can
change it after deployment, the controller included.

`commercialEnabled` is `false` at launch. Calls with `FeeTier.COMMERCIAL` revert until the controller enables it.

### Fee Distribution

```
User Balance
    │
    ├── Protocol Fee ──────► Protocol Treasury (direct transfer)
    │
    └── OTU Amount + Gas Fee ──► ClaimPool (via receiveFunds/receiveFundsETH)
```

Protocol fees never pass through ClaimPool.

### Emergency Withdrawal

`emergencyWithdraw(token)` returns the caller's full balance for a given token. No fees. No token whitelist check — works even if the token was delisted after deposit. Requires SBT.

For ETH the refund is a call to the caller's own address. Off-chain code that reads receipts must account for that; see §9.

### Access Control

| Function | Caller |
|----------|--------|
| `deposit` / `depositETH` | SBT holder |
| `generateOTU` | SBT holder |
| `emergencyWithdraw` | SBT holder |
| `addToken` / `removeToken` | Controller |
| `setClaimPool` | Controller (one-time) |
| `setProtocolTreasury` | Controller |
| `toggleCommercial` | Controller |
| `updateFees` | Controller |
| `transferController` | Controller |

---

## 4. EIP-712 Fee Attestation

Each OTU generation requires an EIP-712 typed data signature from the caller. This creates a human-readable signing prompt in the wallet and an immutable on-chain record of the attestation.

### Domain

```
EIP712Domain(
    string name = "SoulBound Finance",
    string version = "1",
    uint256 chainId,
    address verifyingContract = <DepositPool address>
)
```

### Attestation Struct

```
OTUAttestation(
    address depositor,
    address token,
    uint256 amount,
    uint8 feeTier,
    uint256 nonce,
    string purpose
)
```

### Purpose Strings

| Tier | Purpose String |
|------|---------------|
| CHARITABLE | `"I attest this withdrawal is for charitable, donation, or personal gift purposes"` |
| COMMERCIAL | `"I attest this withdrawal is for commercial or business purposes"` |

The purpose string is hashed (`keccak256`) in the struct. The wallet displays the full typed data to the user before signing.

### Attestation as Legal Record

The EIP-712 signature creates an immutable on-chain record of the user's
purpose declaration at the moment of OTU generation. If a user selects
CHARITABLE for a commercial transaction, they have cryptographically signed
a false attestation on an immutable ledger. Compliance exposure for false
attestations rests with the signer, not the protocol.

### Replay Prevention

The `nonce` field is the caller's current SBT nonce. After `generateOTU` succeeds, the nonce increments, invalidating the signature for reuse. Each attestation is bound to a specific depositor, token, amount, tier, and nonce — it cannot be reused for a different transaction.

### Signature Validation

- Signature length must be exactly 65 bytes.
- `s` value must be in the lower half of the curve order (EIP-2 malleability protection).
- `v` must be 27 or 28.
- `ecrecover` result must not be `address(0)`.
- Recovered address must match the caller.

---

## 5. ClaimPool

Holds funds for OTU redemptions and the gas fund reserve. Processes redemptions via an operator (backend).

### Fund Reception

ClaimPool receives funds exclusively from DepositPool via two explicit functions:

- `receiveFunds(token, otuAmount, gasFee)` — ERC-20 tokens
- `receiveFundsETH(otuAmount, gasFee)` — native ETH (with `msg.value` validation)

These update per-token accounting:
- `redemptionBalance[token]` — available for OTU redemptions
- `gasFundBalance[token]`: the gas fund, which pays for the deployment's on-chain operation (see Gas Fund below)

### Redemption

`processRedemption(recipient, token, amount, redemptionHash)`

- Operator-only.
- Checks `redemptionHash` has not been processed (double-spend prevention).
- Deducts from `redemptionBalance[token]`.
- Transfers tokens to recipient.
- Emits `Redeemed` event.

The recipient address is used for the transfer and emitted in the event. It is not stored in any persistent mapping.

### Batch Redemption

`batchProcessRedemptions(recipients[], token, amounts[], redemptionHashes[])`

Processes multiple redemptions in a single transaction. Single token per batch for gas efficiency. Maximum batch size configurable (default: 50). Skips already-processed hashes without reverting.

### Gas Fund

The gas fund pays for running the deployment on chain: the operator's gas
for redemptions, and a member's gas if the deployment chooses to subsidise
it. It has two sources and one way out.

```mermaid
flowchart LR
    RK["Gas fee on each code<br/>in the code's token"] --> GF[("Gas fund")]
    EH["ETH held by the gas manager<br/>bought with the gas fee,<br/>or supplied by the deployment"] -->|depositGasFundETH| GF
    GF -->|"useGasFund, token"| GW["Gas manager's wallet<br/>or a swap desk"]
    GW -.->|"swaps to ETH"| EH
    GF -->|"useGasFund, ETH"| OW["Operator's wallet<br/>pays redemption gas"]
    GF -->|"useGasFund, ETH"| MS["A member's gas<br/>if subsidised"]
```

`useGasFund(token, amount, target, purpose)` sends `amount` of `token` from
the gas fund to `target`. Gas manager only. `target` must be on the
controller's recipient list, and `amount` cannot exceed
`gasFundBalance[token]`. It is a plain transfer. ETH supported.

`depositGasFundETH()` credits ETH sent by the gas manager to the ETH gas
fund. A plain ETH transfer from the gas manager's address is credited the
same way. ETH from any other sender, except the DepositPool, is refused.

**What the gas manager can reach.** The gas fund, and nothing else.
ClaimPool executes nothing on the gas manager's behalf: `useGasFund` takes
no call data and grants no allowance. Anything done with the funds after
they leave, a swap to ETH for instance, is done by the recipient from its
own address. This is deliberate. A contract that makes calls someone else
wrote lends that caller its whole authority, and this contract also holds
the redemption balance.

**The working cycle.** Gas fees accrue in whatever tokens members use. The
gas manager sends a token's gas fund to a listed address it controls, swaps
it to ETH there, and deposits the ETH back. ETH in the gas fund is then
sent to the operator's wallet as it needs gas.

**A deployment that takes little or no fee** still has operating costs. It
funds the gas fund directly: the gas manager deposits ETH and sends it where
it is needed. The role matters whether or not there is a rake to collect.

### Access Control

| Function | Caller |
|----------|--------|
| `receiveFunds` / `receiveFundsETH` | DepositPool only |
| `processRedemption` | Operator |
| `batchProcessRedemptions` | Operator |
| `useGasFund` | Gas manager |
| `depositGasFundETH` | Gas manager |
| `setDepositPool` | Controller (one-time) |
| `setGasManager` | Controller |
| `setApprovedTarget` | Controller |
| `changeOperator` | Controller |
| `transferController` | Controller |

Role administration is separated from role use. The operator is a pure
execution key: it processes redemptions and nothing else. The controller
(multisig custody expected, matching the controller role on the other
contracts) rotates the operator and gas manager, curates the gas fund
recipient list, and can never move funds directly. A compromised or
lost operator key is rotated out by the controller rather than holding
the role irrecoverably; rotation is a break-glass or planned-migration
action, not routine hygiene.

All role changes carry appointment semantics, not ownership-transfer
semantics: the controller administers every role, and administrative
authority never travels with the role it administers. `changeOperator`
installs an operator; it does not hand the new operator the power to
rotate roles. (Prior to this revision the operator role administered
itself, Ownable-style, so rotating it was an abdication: whoever
received the role received rotation authority with it. That semantic
is the substance of what this revision removes.)

Operator rotation is deliberately single-step. A two-step
propose-and-accept pattern would require the incoming operator key to
sign an acceptance transaction from a general-purpose signing surface,
which conflicts with the intended custody model: the operator key is
generated on an isolated system and loaded once into stateless signing
infrastructure that can only sign redemption batches. The failure mode
two-step guards against (rotation to a wrong address) is non-terminal
here, because the controller retains rotation authority and simply
rotates again. Rotation is a break-glass action (key loss or
compromise) or a planned migration with the platform paused, not
routine hygiene.

---

## 6. SoulBoundDeployer

Deploys all three contracts and configures their linkages atomically.

`deploySystem(protocolTreasury, gasManager, operator, eulaHash, gasFeeBps, tokens[])`

Execution order:

1. Deploy `SoulBoundToken` with the deployer contract as controller
2. Deploy `DepositPool` with the deployer contract as controller
3. Deploy `ClaimPool()` (deployer contract holds controller + operator during wiring)
4. Link: SBT → DepositPool, DepositPool → ClaimPool + Treasury, ClaimPool → DepositPool + Gas Manager
5. Set EULA hash on SBT
6. Whitelist provided tokens on DepositPool
7. Set `operator` on ClaimPool from the parameter
8. Transfer the controller role on all three contracts to `msg.sender`

```mermaid
sequenceDiagram
    participant E as Deploying account
    participant F as SoulBoundDeployer
    participant S as SoulBoundToken
    participant D as DepositPool
    participant C as ClaimPool
    E->>F: deploySystem
    F->>S: deploy, factory holds controller
    F->>D: deploy with the chosen gas fee, factory holds controller
    F->>C: deploy, factory holds controller and operator
    F->>S: link DepositPool, set terms hash
    F->>D: link ClaimPool, set treasury, list tokens
    F->>C: link DepositPool, set gas manager
    F->>C: set operator from the parameter
    F->>S: hand controller to the deploying account
    F->>D: hand controller to the deploying account
    F->>C: hand controller to the deploying account
    Note over E,C: one transaction, and any failure reverts all of it
```

If any step fails, the entire transaction reverts. No partial deployments.
The operator address is set directly to its final value during the atomic
deploy: the role never transits the deploying EOA, and the operator key
signs nothing during deployment.

Recommended deployment ceremony: pass the multisig address for
`protocolTreasury`, `gasManager`, and `operator`; call `deploySystem` from
a disposable EOA; transfer the three controller roles from that EOA to the
multisig; drain the EOA. When execution infrastructure is ready, the
multisig appoints the production operator key via `changeOperator`. Every
role remains recoverable by the multisig thereafter.

Post-deployment, the deploying account holds the controller role on all three contracts, and the operator is whatever address was passed in. The controller roles should be transferred to a multisig.

---

## 7. Role and Trust Model

The protocol has three privileged roles, administered uniformly: every
contract has a controller, the controller administers that contract's
roles and parameters, and administrative authority never travels with the
roles it administers.

**These are high-trust keys.** The protocol does not remove trust from its
privileged roles; it bounds what each can reach and makes each replaceable.
Each key below is to be held as what it is: a key that can move, or appoint
who moves, other people's value.

| Key | What it reaches | If it is compromised | Hold it as |
|-----|-----------------|----------------------|------------|
| Controller | No funds directly. It appoints the operator and the gas manager, lists gas fund recipients, and sets fees and tokens within caps | The deployment: an attacker appoints its own operator | The root of trust. A 3-of-4 multisig or similar |
| Operator | The whole redemption balance, to any address | The redemption balance, until the controller rotates the key | A money-moving key: generated in isolation, held in signing infrastructure that can sign redemptions and nothing else |
| Gas manager | The whole gas fund, to controller-listed recipients only | The gas fund, to the listed recipients, until the controller rotates the key | A money-moving key, with the same care as the operator |

A member's deposit is outside all three: it moves only on the member's own
transaction, and `emergencyWithdraw` needs no one's cooperation.

**Controller** (all contracts): On SBT and DepositPool, can update EULA,
modify fee rates (capped), toggle commercial tier, add/remove tokens, and
set the treasury address. On ClaimPool, appoints the operator and gas
manager and curates the gas fund target whitelist. Cannot access user
funds, cannot generate OTUs on behalf of users, cannot process
redemptions, cannot spend the gas fund. Multisig custody expected.

**The controller is the root of trust.** It moves no funds itself, but it
appoints the two roles that do, so whoever holds the controller holds the
deployment. No contract change alters that: something has to be able to
replace a lost or stolen operator key, and whatever can do that can also
appoint one. The control is custody. Recommendations for any deployment:

- Hold the controller in a multisig: 3-of-4 or similar, with each signer on
  a separate device and, where possible, in a separate place.
- Never a single key, and never the same key as the operator or the gas
  manager.
- Hand the controller roles over from the deploying account to the multisig
  before the pools take any deposit.
- Treat every controller action as a governed change: a new operator, a new
  gas manager, a gas fund recipient, a fee or a token.

**Operator** (ClaimPool): Can process redemptions and batch redemptions,
and nothing else. A pure execution key held by the backend application.
The operator can send funds from ClaimPool's redemption balance to
arbitrary addresses — this is by design, as the operator is the bridge
between off-chain OTU validation and on-chain fund transfer.

**Gas Manager** (ClaimPool): Can send the gas fund to controller-approved
recipients, and top it up with ETH. Cannot access the redemption balance:
the contract executes nothing on its behalf, so its reach is the gas fund
by construction (section 5).

The system assumes the operator is honest. A compromised operator can
drain the ClaimPool redemption balance until the controller rotates it
out; it cannot retain the role against the controller, reach the gas
fund, or alter role administration. Mitigation: operator key should be
generated on an isolated system, held in stateless signing
infrastructure, a secure enclave, or an HSM, with monitoring on ClaimPool
balance and redemption patterns.

The authentication pattern for the human-facing control surfaces that
exercise these roles — stateless, wallet-native, with on-chain operator
enrollment and per-action hardware-confirmed signatures — is specified
separately in [SBA-Auth](https://github.com/SoulboundSecurity/SBA-Auth),
whose contracts follow this role model.

---

## 8. Upgrade Path

The contracts are not upgradeable. There are no proxies and no `delegatecall`. To upgrade:

1. Deploy new contract set.
2. Users withdraw from old DepositPool via `emergencyWithdraw`.
3. Users deposit to new DepositPool.
4. Old ClaimPool operator processes remaining redemptions.

This is intentional. Immutable contracts are auditable contracts.

---

## 9. Off-Chain Integration: Reading Receipts

The contracts do not need an off-chain component, but most deployments have one: a backend that records a generation after `OTUGenerated`, registers an identity after `SBTMinted`, or confirms a payout after `Redeemed`. This section is required practice for any such reader. It applies equally to indexers, analytics, and monitoring.

### An event counts only when the expected contract emitted it

An event's topic is a public hash of its signature. Any contract can emit a log with the same topic and any field values it likes. The only thing that ties a log to this protocol is its emitter, the `address` field of the log entry, which the chain sets and no contract can forge.

A reader must therefore check, for every log it acts on, that `log.address` is the protocol contract that defines that event. Checking the transaction's sender and target is not a substitute: they say who sent the transaction and where it started, not who wrote each log inside it.

### Why this is no longer optional: EIP-7702

Before EIP-7702, a transaction sent by an externally owned account to a protocol contract could only run code the protocol called. A backend that checked "from the member, to DepositPool, succeeded" could reasonably assume every log in the receipt came from the protocol.

EIP-7702 lets an externally owned account delegate to contract code. On any chain that has activated it, an ordinary wallet address can run code whenever it receives a call. "The sender is a wallet" no longer means "no code runs at that address".

The protocol hands control to a user-chosen address in these places:

| Where | Call | Whose code can run |
| --- | --- | --- |
| `DepositPool.emergencyWithdraw` (ETH) | refund to `msg.sender` | the caller's own wallet |
| `ClaimPool.processRedemption` and `batchProcessRedemptions` (ETH) | payout to `recipient` | each recipient |
| `ClaimPool.useGasFund` | call to an approved target | the target |

During any of these calls the receiving address can emit logs, and those logs land in the same receipt as the protocol's own. A wallet with delegated code can call `emergencyWithdraw` and, inside the refund, emit a log shaped exactly like `OTUGenerated` for an amount it never funded. The transaction is from that wallet, to DepositPool, and successful.

The contracts are unaffected. They follow checks-effects-interactions, balances are settled before the call, and no log changes contract state. No funds can be taken from DepositPool or ClaimPool this way. The exposure is entirely in a reader that trusts the log: a backend that records a generation from it has created a claim on ClaimPool that no deposit backs, and its operator will pay it.

### Required checks

For every receipt an off-chain component acts on:

1. The transaction succeeded.
2. `to` is the protocol contract the action belongs to.
3. `from` is the authenticated party, where the action is tied to one.
4. Each log is considered only if `log.address` is the contract that defines the event. Filter before decoding. Do not take the first log whose topic matches.
5. The event's own fields name the authenticated party (for example `OTUGenerated.user` is the caller).
6. The transaction hash has not been used for this purpose before.

| Event | The only valid emitter |
| --- | --- |
| `Deposited`, `DepositedETH`, `OTUGenerated`, `EmergencyWithdrawal` | DepositPool |
| `SBTMinted`, `NonceIncremented` | SoulBoundToken |
| `FundsReceived`, `Redeemed`, `BatchRedeemed`, `GasFundUsed` | ClaimPool |

Never treat an address as codeless because it is, or was, an externally owned account. Delegation can be set and cleared between transactions.

### Recipients with code

For the same reason, an ETH payout can run recipient code. A recipient that reverts or consumes its gas makes that payout fail, and in a batch the whole batch reverts. An operator that admits redemptions off-chain should simulate each ETH payout from the operator address, with the real amount and the gas the batch will give it, before queueing it. Payouts of the supported ERC-20 tokens do not call the recipient.
