# XFN Interledger Bridge: flow, branches and edge cases

This document describes how a XFN transfer moves between two chains through `InterledgerBridge`
and `FortisNetToken`, what every participant can and cannot do, every state the two contracts can
be in, every way each step can fail, what happens to funds in each case, and how to get out of each
stuck state. It is written against version 1 of the bridge and the current token. Where a statement
is backed by a test, the test is named in the final section.

Amounts are in XFN base units unless stated otherwise. "Source" is the chain a transfer leaves,
"destination" the chain it arrives on. Between two EVM chains the same bridge and token code runs on
both; a counterpart with a different account model runs its own implementation of the same
protocol, outside this repository, and this document describes the EVM end. Each bridge instance is
paired with exactly one counterpart and the pairing is immutable.

To connect more than two chains, see [the hub](hub.md), which speaks this protocol on many routes at once.

## 1. What the bridge is

XFN is one token with one global supply target, deployed independently on several chains. Moving
tokens between chains **burns** them on the source and **mints** them on the destination. No chain
holds a reserve for another, and no chain can read another's state. Two facts follow:

- Each token deployment enforces only its own local cap. The global invariant, "sum of local supplies
  plus burns awaiting mint equals the initial supply", is a property the bridge and its operators
  must maintain and that an off-chain monitor must verify.
- The token trusts the bridge contract and the bridge contract trusts two validator groups. Nothing
  on chain verifies the other chain. A transfer is only as sound as the validators attesting it.

The escrow-and-burn design exists so that a transfer can be **aborted at any point before the burn**
and the depositor gets their tokens back on the source chain. After the burn there is no way back:
the only remaining outcome is a mint on the destination, which can be retried indefinitely.

## 2. Actors and trust

| Actor | Holds | Can | Cannot |
|---|---|---|---|
| Depositor | XFN on the source | Lock tokens, choose recipient and deadlines, hold the preimage that unlocks the burn | Change recipient or amount after locking; refund before `refundAfter` |
| Recipient | Nothing | Receive the minted amount | Anything; it is a committed address |
| Relayer | Nothing | Submit any valid certificate to any function | Choose the recipient, redirect funds, or make anything happen without the certificate |
| Validator group A | Keys in group A | Attest a finalized source lock (`LOCK_FINALIZED`), a finalized destination registry (`REGISTRY_FINALIZED`), and co-sign burns, refunds and supply | Authorize a burn alone; mint alone |
| Validator group B | Keys in group B | Authorize a burn (`AUTHORIZE_BURN`) and co-sign mints, cancellations and supply | Register or process alone; mint alone |
| Bridge administrator | `DEFAULT_ADMIN_ROLE` on the bridge | Set the counterpart once, rotate validator groups | Mint, burn, refund or touch any transfer directly |
| Token administrator | `DEFAULT_ADMIN_ROLE` on the token | Appoint or clear the bridge as minter, register counterpart chains (permanently), set the bridge fee, limit and treasury, resume after pauses | Mint for the bridge, burn for the bridge, change or remove a registered chain |
| Bridge pauser | `BRIDGE_MINTER_PAUSE_ROLE` on the token | Stop inbound mints | Resume mints; stop transfers, locks, burns or refunds |

**Trust boundaries that matter:**

- **Safety of minting** requires *both* groups to sign `BURN_FINALIZED` for the same transfer ID and
  the same burn evidence. One honest group is enough to prevent an unbacked mint.
- **Liveness and the burn** rest on the groups separately. Group A alone attests that the destination
  registry exists before the source is allowed to burn. If group A lies, the source burns for a
  registry that does not exist, and since registration closes at `refundAfter`, the tokens are gone
  with nothing to mint. Group B alone authorizes the burn. Neither group alone can mint.
- **The bridge administrator is a super-user by indirection.** Rotating the validator groups to keys
  it controls lets it sign anything, including an unbacked mint. The role must sit behind a
  Timelock, and `ValidatorsConfigured` must be monitored like a mint authority change.
- **The token administrator can strand but not steal.** Clearing the minter, lowering the limit,
  raising the fee above a transfer's minimum, disabling a chain, or pausing bridge minting all block completion of
  in-flight transfers until reversed; none of them moves anyone's balance.
- **A non-EVM counterpart is outside this repository.** This contract is always the EVM end of a
  route. The implementation at the other end must enforce the same two-group authorization, whether
  by verifying the same secp256k1 group certificates under a defined domain or through that chain's
  native multi-signature scheme. Nothing on this side changes with the counterpart: the token
  trusts this bridge, and this bridge trusts the two validator groups, whatever chain they attest.

## 3. Building blocks

### 3.1 The transfer and its ID

Every transfer is one `Transfer` struct, committed in full at lock time:

| Field | Set from | Meaning |
|---|---|---|
| `sourceChainId`, `sourceBridge`, `sourceToken` | the locking bridge | Where the tokens leave; the bridge and token are the locking bridge's own EVM parties |
| `destinationChainId`, `destinationBridge`, `destinationToken` | the locking bridge's configured counterpart | Where they arrive; the parties are encoded per the counterpart's chain type |
| `nonce` | the locking bridge's counter | Makes otherwise identical locks distinct |
| `depositor` | `msg.sender` of the lock, as an EVM party | Who is refunded on abort |
| `recipient` | depositor's argument, a party on the destination chain | Who is minted to; never changeable |
| `amount` | **measured**: bridge balance after the pull minus before | What was actually escrowed, so what will be burned and what the mint is based on |
| `minimumRecipientAmount` | depositor's argument | Least net amount the recipient will accept after the destination bridge fee |
| `hashlock` | depositor's argument, `sha256(preimage)` | The depositor's veto over the burn |
| `refundAfter` | depositor's argument | From when an unprocessed lock can be refunded |
| `burnBefore` | depositor's argument | Until when a processing lock can burn; from when it can be cancelled |

Every party (`sourceBridge`, `sourceToken`, `destinationBridge`, `destinationToken`, `depositor`,
`recipient`) is a `bytes32` naming one account on one chain, encoded per the type of that chain. A
chain type is the layout of accounts on a chain, not a named chain; a chain is registered under the
type its accounts fit. The rule is fixed in `ChainTypes` and every participant applies the same one:

| Chain type | Encoding of a party in `bytes32` |
|---|---|
| EVM | 12 zero bytes, then the 20-byte address (the `uint160` value) |
| RAW32 | an opaque 32-byte account identifier, used as is; any non-zero value |
| TAGGED20 | byte 0 flags (`0` = no tag, `1` = destination tag present), bytes 1-4 the destination tag as a big-endian `uint32` (zero when absent), bytes 5-11 zero, bytes 12-31 the 20-byte account identifier |

A zero party is never valid on any chain. An EVM party with any upper byte set is malformed; a
TAGGED20 party is malformed when the account identifier is zero, the flags byte is neither `0` nor
`1`, the reserved bytes are non-zero, or a tag is present without the flag. Where one account both
issues the token and operates the bridge, the two parties may be equal. This bridge only ever mints
to and refunds EVM parties, which it decodes to addresses; the counterpart-side parties are
validated against the chain type the local token has registered for the counterpart chain.

The transfer ID is `keccak256(abi.encode(BRIDGE_TRANSFER_V1, transfer))`, with
`BRIDGE_TRANSFER_V1 = keccak256("FNX_BRIDGE_TRANSFER_V1")`, and the EIP-712 domain version is
`"1"`. Because both bridge parties, the depositor, the hashlock and the nonce are inside the hash,
IDs never collide across deployments or routes, and no field can be altered without changing the
ID. Every certificate and every state entry on both chains is keyed by this one value, and so are
the token's `BridgeBurn` and `BridgeMint` events.

### 3.2 Receipts and evidence

Off-chain facts enter the contracts as `Receipt` structs with four fields: `transactionReference`,
`index`, `blockNumber` and `blockHash`. The first two are derived by one rule on every chain,
whatever type it is registered under:

| Field | Rule | On an EVM chain |
|---|---|---|
| `transactionReference` | the transaction's identifier when it is 32 bytes, else its `sha256` digest | the transaction hash |
| `index` | the event's position inside that transaction under the chain's own ordering; `0` where a transaction carries exactly one such event | the event's block-relative JSON-RPC `logIndex`, not its position in the receipt |

Solidity has no 64-byte value type, so a longer transaction identifier is referenced by a 32-byte
digest that anyone can recompute; the identifier itself is never stored on chain. The contracts
check only that the transaction reference, block hash and block number are non-zero; the meaning of
a receipt is attested by validators, not verified on chain. `BurnEvidence` wraps the receipt of the
source burn plus the source supply immediately after the burn, which is informational.

At mint time the token receives the source chain ID, the burn's `transactionReference` as
`sourceBurnReference` and its `index` as `sourceBurnIndex`, and derives
`sourceBurnId = keccak256(abi.encode(sourceChainId, sourceBurnReference, sourceBurnIndex))`, exposed
as `computeSourceBurnId`. This is the token's second replay key, independent of the transfer ID: the
same source burn can never be minted twice, whatever transfer ID it is presented under. The token
cannot inspect the source chain; the derivation above is the same for every registered chain, and
the bridge and its validators are relied on to apply it.

### 3.3 Certificates

A `Certificate` carries `epoch`, `validUntil`, `signaturesA` and `signaturesB`. Every gated function
recomputes an EIP-712 digest over `(stage, transferId, evidenceHash, epoch, validUntil)` under the
domain of **the bridge that consumes it** on **the chain it runs on**, so a certificate for one
bridge or one chain is meaningless on any other. The checks are strict:

- `epoch` must equal the bridge's current `validatorEpoch`, and `block.timestamp <= validUntil`,
  else `InvalidCertificate`. A validator rotation increments the epoch and invalidates every
  outstanding certificate at once; the transfers themselves are untouched and are simply re-signed.
- Each required group must supply **exactly** its quorum of signatures, no more, else
  `InvalidCertificate`. Signers must recover to strictly ascending addresses that belong to that
  group, else `InvalidSignature`. Duplicates, unsorted lists, and members of the other group fail.
- Which groups are required is fixed per stage:

| Stage | Function | Group A | Group B |
|---|---|---|---|
| `LOCK_FINALIZED` | `registerTransfer` (destination) | required | ignored |
| `REGISTRY_FINALIZED` | `markProcessing` (source) | required | ignored |
| `AUTHORIZE_BURN` | `burnTransfer` (source) | ignored | required |
| `BURN_FINALIZED` | `mintFromBurn` (destination) | required | required |
| `REFUND_FINALIZED` | `cancelRegistration` (destination) | required | required |
| `SUPPLY_FINALIZED` | `reportRemoteSupply` (either) | required | required |

Groups are configured with at most 32 members each, disjoint, no zero addresses, and a non-zero
quorum no larger than the group. Disjoint addresses are enforced; operational independence is not
something a contract can check.

How one certificate comes to exist:

```mermaid
sequenceDiagram
    participant R as Relayer
    participant VA as Validator in group A
    participant VB as Validator in group B
    participant DB as Consuming bridge

    R->>VA: request with stage, transfer ID, evidence and validUntil
    R->>VB: the same request
    VA->>VA: re-read the fact from its own RPC, at or below its finalized head
    VB->>VB: re-read the fact from its own RPC, at or below its finalized head
    VA-->>R: EIP-712 signature over (stage, id, evidenceHash, epoch, validUntil)
    VB-->>R: EIP-712 signature over the same digest
    R->>R: keep exactly the quorum of each required group, sorted by signer address
    R->>DB: call with Certificate(epoch, validUntil, signaturesA, signaturesB)
    DB->>DB: recompute the digest, check epoch and expiry, recover signers, enforce group and quorum
```

### 3.4 What the token grants the bridge

The token appoints exactly one bridge per chain, in two steps separated by a fixed 2-day
`CONFIG_DELAY`: `proposeBridgeMinter(bridge)` by the administrator, then `activateBridgeMinter()` by
anyone once the delay has passed and within the 7-day `PROPOSAL_WINDOW`. Removal (`clearBridgeMinter`,
which also cancels a pending proposal) has no delay of its own, and a pending proposal can be
withdrawn by the administrator or the token's emergency pauser (`cancelBridgeMinterProposal`). An
administrator handover or renounce voids every pending proposal. With the appointment come:

- `BRIDGE_MINTER_ROLE`: the right to call `mintForBridge` (inbound) and `burnForBridge` (outbound).
  A bridge without it can complete neither direction.
- `FEE_EXEMPT_ROLE`: the transfer fee is never charged when the bridge is a party. Locks, refunds and
  burns are fee-free; the destination bridge fee is the single charge for bridging. The role is
  locked while the appointment lasts and released when the bridge is replaced.
- Exclusions: the minter can never be the administrator, the pending administrator, or hold
  `RECOVERY_ROLE`.

Independently of the appointment, the token keeps a **chain registry**, its own allowlist of
counterpart chains. The bridge validates its counterpart itself; the registry is defence in depth for
a token that cannot know which bridge it is talking to. It records facts about a chain, its
identifier and the layout of its accounts, and nothing about policy: whether a route is open, paused
or closed is decided by the bridge that operates it and by its validators, so a registration is
permanent and there is no way to disable one.

- `proposeChain(chainId, chainType)`, `DEFAULT_ADMIN_ROLE`, then `activateChain(chainId)` by anyone
  after the same fixed 2-day `CONFIG_DELAY` (`cancelChainProposal` withdraws it instantly): registers
  a counterpart with one of the
  `ChainTypes` constants (`EVM = 1`, `RAW32 = 2`, `TAGGED20 = 3`), the layout of accounts on that
  chain as in 3.1. It refuses the zero ID and the local chain ID (`InvalidChainId`), an unknown
  type (`InvalidChainType`) and an ID already registered (`ChainAlreadyRegistered`). The type is
  immutable once set, because the bridge validates every party it commits to in a transfer with
  that chain against it, so changing it would re-interpret every party already committed under
  that ID. A mistyped registration cannot be fixed or removed: register the correct chain under a
  fresh ID and never pair a bridge with the wrong one.
- `getChainType(chainId)` returns the registered chain type, `0` when unregistered. The bridge
  reads it once, at `setCounterpart`, to learn and store the counterpart's type, and never consults
  the registry again.
- `mintForBridge` refuses an unregistered source and `burnForBridge` an unregistered destination,
  both with `ChainNotRegistered(chainId)`. In a correctly paired deployment neither is reachable,
  because `setCounterpart` requires the registration first; they guard against a bridge paired
  with a chain governance never approved.

Chain identifiers are `uint64`: the EIP-155 ID for an EVM chain and a governance-assigned value for
a chain without one, kept above `2**32` by convention so it can never collide with an EVM chain ID.
Because `setCounterpart` derives the counterpart's type from this registry, a chain must be
registered on the token before its bridge can be paired.

### 3.5 Deadlines

The depositor chooses `refundAfter` and `burnBefore` at lock time; the contract requires only
`now < refundAfter < burnBefore`. There is no upper bound. Validators are expected to decline to
attest transfers whose windows do not leave room for finality on both chains. Thirty and ninety
minutes appear in the tests as examples, not as recommendations.

```mermaid
gantt
    title Example windows for a lock at 00:00 with refundAfter at 00:30 and burnBefore at 01:30
    dateFormat YYYY-MM-DD HH:mm
    axisFormat %H:%M
    todayMarker off
    section Deadlines
    refundAfter                                   :milestone, m1, 2026-01-01 00:30, 0m
    burnBefore                                    :milestone, m2, 2026-01-01 01:30, 0m
    section Certificate-gated steps
    registerTransfer and markProcessing (Locked)  :a1, 2026-01-01 00:00, 2026-01-01 00:30
    burnTransfer (Processing)                     :a2, 2026-01-01 00:00, 2026-01-01 01:30
    mintFromBurn (Burned) has no deadline         :a3, 2026-01-01 00:00, 2026-01-01 02:00
    cancelRegistration (AwaitingBurn)             :a4, 2026-01-01 01:30, 2026-01-01 02:00
    section Permissionless steps
    refundDeposit (Locked)                        :b1, 2026-01-01 00:30, 2026-01-01 02:00
    cancelProcessing (Processing)                 :b2, 2026-01-01 01:30, 2026-01-01 02:00
```

## 4. State machines

### 4.1 Source deposit

```mermaid
stateDiagram-v2
    direction LR
    [*] --> Locked: lockForBridge
    Locked --> Processing: markProcessing, before refundAfter, group A
    Locked --> Refunded: refundDeposit, from refundAfter, anyone
    Processing --> Burned: burnTransfer, before burnBefore, preimage plus group B
    Processing --> Cancelled: cancelProcessing, from burnBefore, anyone
    Burned --> [*]
    Refunded --> [*]
    Cancelled --> [*]
    note right of Burned
        Terminal on the source. The only way forward is a
        destination mint, which has no deadline.
    end note
```

| From | Action | Who | When | Extra guard | Result | Events |
|---|---|---|---|---|---|---|
| None | `lockForBridge` | depositor | any time | counterpart set; recipient a well-formed party for the counterpart chain type and not the counterpart bridge or token; amount, hashlock, deadlines valid; measured amount within the depositor's minimums | Locked, `totalLocked += amount` | token `Transfer(depositor → bridge)`, `TransferLocked(id, transfer)` |
| Locked | `markProcessing` | anyone with a group-A certificate | `t < refundAfter` | valid registry receipt | Processing, registry receipt hash stored | `TransferProcessing(id, receipt)` |
| Locked | `refundDeposit` | anyone | `t ≥ refundAfter` | token accepts the transfer to the depositor | Refunded, `totalLocked -= amount`, `totalRefunded += amount` | token `Transfer(bridge → depositor)`, `TransferRefunded(id, depositor, amount, false)` |
| Processing | `burnTransfer` | anyone with the preimage and a group-B certificate | `t < burnBefore` | certificate binds to the stored registry receipt hash; token accepts the burn, which needs the destination chain registered | Burned, `totalLocked -= amount`, `totalBurned += amount` | token `Transfer(bridge → 0)`, token `BridgeBurn(id, bridge, destinationChainId, amount)`, `TransferBurned(id, amount, supplyAfter, registryReceiptHash)` |
| Processing | `cancelProcessing` | anyone | `t ≥ burnBefore` | token accepts the transfer to the depositor | Cancelled, counters as for refund | token `Transfer(bridge → depositor)`, `TransferRefunded(id, depositor, amount, true)` |

Refunded, Cancelled and Burned are terminal. Every function checks the status first, so a call on a
terminal deposit fails with `InvalidState` before any deadline or certificate is looked at.

### 4.2 Destination registry

```mermaid
stateDiagram-v2
    direction LR
    [*] --> AwaitingBurn: registerTransfer, before refundAfter, group A
    AwaitingBurn --> Minted: mintFromBurn, no deadline, groups A and B
    AwaitingBurn --> Cancelled: cancelRegistration, from burnBefore, groups A and B
    Minted --> [*]
    Cancelled --> [*]
    note right of Cancelled
        Only reachable once the source can no longer burn,
        so a registry is never cancelled under a live deposit.
    end note
```

| From | Action | Who | When | Extra guard | Result | Events |
|---|---|---|---|---|---|---|
| None | `registerTransfer` | anyone with a group-A certificate | `t < refundAfter` | transfer addressed to this bridge and this token from the counterpart, with a well-formed EVM recipient and a depositor well formed for the counterpart chain type; valid lock receipt | AwaitingBurn, relayer and lock receipt recorded | `TransferRegistered(id, relayer, receipt)` |
| AwaitingBurn | `mintFromBurn` | anyone with an A+B certificate | any time | transfer addressed correctly; valid burn receipt; token accepts the mint, which needs the source chain registered | Minted, evidence stored, `totalMinted += amount` | token `Transfer(0 → recipient)`, if fee: token `Transfer(0 → treasury)` and `BridgeFeeCollected`, token `BridgeMint(...)`, `TransferMinted(id, recipient, gross, net, fee, evidence)` |
| AwaitingBurn | `cancelRegistration` | anyone with an A+B certificate | `t ≥ burnBefore` | valid refund receipt | Cancelled, refund receipt stored | `RegistryCancelled(id, receipt)` |

A registry that was opened but whose source was refunded before processing simply stays
`AwaitingBurn`. That is harmless: minting it would need both groups to attest a burn that never
happened. It can be closed for bookkeeping with `cancelRegistration` once `burnBefore` has passed.

## 5. The happy path, step by step

```mermaid
sequenceDiagram
    autonumber
    participant Alice as Depositor
    participant SB as Bridge S
    participant ST as Token S
    participant A as Group A
    participant B as Group B
    participant R as Relayer
    participant DB as Bridge D
    participant DT as Token D

    Alice->>SB: lockForBridge(recipient, amount, minimums, hashlock, refundAfter, burnBefore)
    SB->>ST: transferFrom(depositor to Bridge S)
    Note over SB: Locked. TransferLocked(id, transfer)
    A->>R: LOCK_FINALIZED certificate over the lock receipt
    R->>DB: registerTransfer(transfer, lockReceipt, cert)
    Note over DB: AwaitingBurn. TransferRegistered(id, relayer, receipt)
    A->>R: REGISTRY_FINALIZED certificate over the registry receipt
    R->>SB: markProcessing(id, registryReceipt, cert)
    Note over SB: Processing. TransferProcessing(id, receipt)
    B->>R: AUTHORIZE_BURN certificate bound to the registry receipt hash
    Alice->>R: reveal the preimage
    R->>SB: burnTransfer(id, preimage, cert)
    SB->>ST: burnForBridge(id, chain D, amount)
    Note over ST: Transfer(Bridge S to 0). BridgeBurn(id, bridge, chain D, amount)
    Note over SB: Burned. TransferBurned(id, amount, supplyAfter, receiptHash)
    A->>R: BURN_FINALIZED signatures over the burn evidence
    B->>R: BURN_FINALIZED signatures over the same evidence
    R->>DB: mintFromBurn(transfer, burnEvidence, cert)
    DB->>DT: mintForBridge(id, chain S, burn reference, burn index, recipient, gross, minimum)
    Note over DT: Transfer(0 to recipient). BridgeFeeCollected when a fee applies. BridgeMint(id)
    Note over DB: Minted. TransferMinted(id, recipient, gross, net, fee, evidence)
```

Setting: Alice on chain S sends 100 to Bob on chain D. Both bridges are appointed minters on their
local tokens, and each token has the other chain registered. No fees unless stated.

1. **Lock, chain S.** Alice approves the bridge and calls `lockForBridge(bob, 100, 100, 0, hashlock,
   refundAfter, burnBefore)`, where `bob` is Bob's account encoded as a party for chain D. The
   bridge checks that `bob` is well formed for D's chain type, the type it stored at pairing,
   pulls 100, measures that it received 100, builds the `Transfer` with Alice and its own bridge and
   token as EVM parties, computes `id`, stores it as `Locked`, and emits `TransferLocked(id,
   transfer)`. On the token: `Transfer(alice → bridge, 100)`. `totalLocked = 100`. Chain S supply
   unchanged.
2. **Register, chain D.** Group A observes the finalized lock and signs `LOCK_FINALIZED` over the lock
   receipt. Any relayer calls `registerTransfer(transfer, lockReceipt, cert)`. The registry becomes
   `AwaitingBurn` and records who relayed it. `TransferRegistered(id, relayer, receipt)`.
3. **Process, chain S.** Group A observes the finalized registration and signs `REGISTRY_FINALIZED`
   over the registry receipt. `markProcessing(id, registryReceipt, cert)` moves the deposit to
   `Processing` and stores the receipt hash. From here the ordinary refund is closed.
   `TransferProcessing(id, receipt)`.
4. **Burn, chain S.** Group B independently checks both finalized states and signs `AUTHORIZE_BURN`
   over the same registry receipt hash. Alice reveals her preimage. `burnTransfer(id, preimage, cert)`
   marks the deposit `Burned`, moves 100 from `totalLocked` to `totalBurned`, and calls the token's
   `burnForBridge(id, D, 100)`. The token checks that chain D is registered. On the token:
   `Transfer(bridge → 0, 100)` then `BridgeBurn(id, bridge, D, 100)`. Then
   `TransferBurned(id, 100, supplyAfterBurn, registryReceiptHash)`. Chain S supply falls by 100.
5. **Mint, chain D.** Both groups observe the finalized burn and sign `BURN_FINALIZED` over the burn
   evidence. `mintFromBurn(transfer, evidence, cert)` marks the registry `Minted`, stores the
   evidence, adds 100 to `totalMinted`, and calls the token's `mintForBridge` with the transfer ID,
   source chain, the receipt's transaction reference and index as burn reference and burn index,
   the recipient decoded to Bob's address, gross 100 and minimum 0. The token checks that chain S is
   registered. On the token: `Transfer(0 → bob, 100)`,
   `BridgeMint(id, S, burnReference, burnIndex, bob, 100, 100)`. Then
   `TransferMinted(id, bob, 100, 100, 0, evidence)`. Chain D supply rises by 100. The token stores a
   `BridgeMintRecord` under `id` and maps `sourceBurnId` to `id`.

After step 5: `S.totalSupply + D.totalSupply` is unchanged from before step 1; `S.totalBurned = 100`,
`D.totalMinted = 100`, both `totalLocked = 0`. Every token-level event on both chains carries `id`.

### 5.1 The two abort paths

```mermaid
sequenceDiagram
    participant Alice as Depositor
    participant SB as Bridge S
    participant A as Group A
    participant B as Group B
    participant R as Relayer
    participant DB as Bridge D

    rect rgb(235, 235, 235)
    Note over Alice,DB: Abort before processing. Nobody registered and processed in time.
    R->>SB: refundDeposit(id), from refundAfter, by anyone
    SB->>Alice: transfer(amount)
    Note over SB: Refunded. TransferRefunded(id, depositor, amount, wasProcessing false)
    Note over DB: registerTransfer now reverts InvalidDeadline, so no registry can ever open
    end

    rect rgb(235, 235, 235)
    Note over Alice,DB: Abort after processing. The burn did not happen before burnBefore.
    R->>SB: cancelProcessing(id), from burnBefore, by anyone
    SB->>Alice: transfer(amount)
    Note over SB: Cancelled. TransferRefunded(id, depositor, amount, wasProcessing true)
    A->>R: REFUND_FINALIZED signatures over the refund receipt
    B->>R: REFUND_FINALIZED signatures over the same receipt
    R->>DB: cancelRegistration(transfer, refundReceipt, cert), from burnBefore
    Note over DB: Cancelled. RegistryCancelled(id, refundReceipt)
    end
```

A burned deposit has no abort path: once `TransferBurned` exists the only remaining outcome is a
destination mint, retried for as long as it takes.

## 6. Fees along the path

Two fees exist and they never stack for an appointed bridge.

**Transfer fee** (`transferFeeBps`, on ordinary transfers). The appointed bridge holds
`FEE_EXEMPT_ROLE`, and the fee is waived whenever either party is exempt, so the lock leg
(depositor → bridge), the refund leg (bridge → depositor) and the burn are all fee-free. Two
consequences for a bridge that is **not** the appointed minter, for instance before appointment or
after replacement:

- On lock, the bridge receives `amount − fee` and commits to that measured amount. The depositor's
  `minimumReceived` is the protection: if the measured amount is below it, the lock reverts with
  `InvalidAmount` and nothing is escrowed.
- On refund or cancellation, the depositor receives the escrowed amount minus the fee again. A 2%
  fee turns 100 into 98 escrowed and 96.04 refunded.

Such a bridge also cannot burn, since `burnForBridge` needs the minter role, so a transfer through it
can only ever end in a refund.

**Bridge fee** (`bridgeFeeBps`, on `mintForBridge` only). Charged out of the gross at the destination:
`fee = gross × bps / 10 000` rounded down, `net = gross − fee`. The recipient gets `net`, the treasury
gets `fee`, and `net + fee == gross == burned amount`, so the global supply is exactly conserved. It is
waived when the recipient holds `FEE_EXEMPT_ROLE`, which includes the treasury itself. When the fee
rounds to zero, no treasury leg and no `BridgeFeeCollected` are emitted.

The depositor's `minimumRecipientAmount` is checked against `net`. If the destination bridge fee is
raised after the burn so that `net < minimumRecipientAmount`, the mint reverts with
`MinimumRecipientAmountNotMet(net, minimum)` and the transfer is stranded until the fee is lowered
again. A depositor who wants a hard floor should set it; one who sets it equal to the gross accepts
no fee at all and will be stranded by any non-zero fee.

## 7. Every branch, by step

Reverts are listed in the order the code checks them. Unless noted, a revert leaves **no state
change** on either chain: the bridge's status and counters are written in the same transaction as
the token call, so a token revert unwinds them too.

### 7.1 `lockForBridge` (source)

| Condition | Revert | Notes |
|---|---|---|
| Called on a chain other than the bridge's | `WrongChain` | Protects against forks and misdeployment |
| Counterpart not configured | `InvalidConfiguration` | Nothing can be locked before `setCounterpart` |
| `amount == 0` | `InvalidAmount` | |
| `recipient` not a well-formed party for the counterpart chain type (zero, or malformed per the encoding in 3.1), or equal to `counterpartBridge` or `counterpartToken` | `InvalidParty` | Neither destination contract is ever a valid recipient: the token refuses to mint to itself, so such a transfer would burn here and never mint there |
| `hashlock == 0` | `InvalidPreimage` | |
| `refundAfter <= now` or `burnBefore <= refundAfter` | `InvalidDeadline` | |
| Allowance or balance short | token `ERC20InsufficientAllowance` / `ERC20InsufficientBalance` | |
| Measured amount is zero, below `minimumReceived`, or below `minimumRecipientAmount` | `InvalidAmount` | Only reachable when the bridge is not fee-exempt |

On success the depositor cannot change anything. Two locks with identical parameters get different
IDs through the nonce. A recipient that is a smart wallet on the destination must be given
explicitly; the bridge does not assume `recipient == depositor`, and cannot, since the depositor is
an EVM party and the recipient may be an account with a different layout. For an EVM counterpart
the recipient is the 20-byte address left-padded with 12 zero bytes.

### 7.2 `registerTransfer` (destination)

| Condition | Revert |
|---|---|
| Wrong chain | `WrongChain` |
| Counterpart not configured, or any field not matching this route: source chain, bridge or token not the counterpart; destination chain, bridge or token not this one; recipient not a well-formed EVM party (zero or upper bytes set), or this bridge or this token; depositor not a well-formed party for the counterpart chain type; amount zero; minimum above amount; hashlock zero; `refundAfter` zero; `burnBefore <= refundAfter` | `InvalidTransfer` |
| `now >= refundAfter` | `InvalidDeadline` |
| Receipt with a zero transaction reference, zero block hash or zero block number | `InvalidReceipt` |
| Registry already exists (any status) | `InvalidState` |
| Certificate epoch stale or expired, wrong signature count, unsorted, duplicate, or non-group-A signer | `InvalidCertificate` / `InvalidSignature` |

Registration closes at `refundAfter` because from that moment the source may refund. A transfer that
was refunded on the source can therefore never gain a registry later. The registry records
`registeredBy = msg.sender` for accountability; the relayer gains no rights from it.

### 7.3 `markProcessing` (source)

| Condition | Revert |
|---|---|
| Wrong chain | `WrongChain` |
| Deposit not `Locked` | `InvalidState` |
| `now >= refundAfter` | `InvalidDeadline` |
| Invalid receipt | `InvalidReceipt` |
| Certificate not valid for group A | `InvalidCertificate` / `InvalidSignature` |

At exactly `refundAfter` processing is refused and refund is allowed, so the two can never both
happen. The registry receipt hash stored here is what the burn certificate must later bind to.

### 7.4 `burnTransfer` (source)

| Condition | Revert | State after |
|---|---|---|
| Wrong chain | `WrongChain` | unchanged |
| Deposit not `Processing` | `InvalidState` | unchanged |
| `now >= burnBefore` | `InvalidDeadline` | unchanged; the deposit is now cancellable instead |
| `sha256(preimage) != hashlock` | `InvalidPreimage` | unchanged |
| Certificate not valid for group B, or signed over a different registry receipt hash | `InvalidCertificate` / `InvalidSignature` | unchanged |
| Bridge is not the token's appointed minter | token `AccessControlUnauthorizedAccount(bridge, BRIDGE_MINTER_ROLE)` | unchanged; cancellable after `burnBefore` |
| Counterpart chain not registered on the token | token `ChainNotRegistered(destinationChainId)` | unchanged; unreachable in a correctly paired deployment, because `setCounterpart` required the registration and registrations are permanent. It guards a bridge paired with a chain governance never approved: a burn toward a chain that could never mint would be the point of no return, a refused burn keeps the deposit cancellable after `burnBefore` |

The burn amount is the measured escrow and the destination is always the counterpart chain, passed
as `uint64`. `burnForBridge` refuses a zero amount or a zero transfer ID, but neither can reach it
from the bridge. The token's `BridgeBurn(id, bridge, destinationChainId, amount)` is emitted before
the bridge's `TransferBurned`, and the two must agree one to one by ID in any reconciliation.

**Withholding the preimage** is the depositor's veto. If Alice never reveals it, the burn cannot
happen, and after `burnBefore` anyone can cancel and return her escrow. The counterparty loses
nothing but time.

### 7.5 `mintFromBurn` (destination)

Bridge-side checks first:

| Condition | Revert |
|---|---|
| Wrong chain | `WrongChain` |
| Transfer not addressed to this route, recipient not a well-formed EVM party, or depositor malformed for the counterpart chain type (same list as registration) | `InvalidTransfer` |
| Invalid burn receipt | `InvalidReceipt` |
| Registry not `AwaitingBurn` (never registered, already minted, or cancelled) | `InvalidState` |
| Certificate not valid for **both** groups | `InvalidCertificate` / `InvalidSignature` |
| Source chain ID above 2^64−1, receipt index above 2^32−1, or amount or minimum above 2^128−1 | `SafeCastOverflowedUintDowncast` |

The recipient is decoded from its EVM party to an address for the token call; `_validateIncoming`
has already required it to be well formed, so the cast is exact.

Then the token's checks, in its order. All of them unwind the bridge's status change and counter:

| Condition | Token revert | How it is resolved |
|---|---|---|
| Bridge not the appointed minter | `AccessControlUnauthorizedAccount` | Token administrator re-appoints a minter |
| Bridge minting paused | `BridgeMintingPaused` | Administrator `unpauseBridge`; same certificate works if still valid |
| Recipient is the token contract | `InvalidAddress` | Unreachable: registration already refuses it |
| Gross above `maxBridgeMintAmount` | `BridgeMintAmountTooHigh(gross, limit)` | Administrator raises the limit; lowering it after burns strands every burned transfer above it |
| Transfer ID zero or burn reference zero | `InvalidBridgeMintEvidence` | Unreachable: the ID is a hash and the bridge refuses a zero transaction reference |
| Source chain not registered on this token | `ChainNotRegistered(sourceChainId)` | Unreachable in a correctly paired deployment, because `setCounterpart` required the registration and registrations are permanent. Reaching it means the bridge is paired with a chain governance never approved: a misconfiguration to investigate, not a state to retry out of |
| Transfer ID already minted | `BridgeTransferAlreadyMinted(id)` | Unreachable: the bridge's registry would already be `Minted` |
| Same source burn already minted under another ID | `SourceBurnAlreadyMinted(sourceBurnId, otherId)` | Permanent, and a red flag: two transfer IDs were attested against one burn |
| `net < minimumRecipientAmount` | `MinimumRecipientAmountNotMet(net, minimum)` | Administrator lowers the bridge fee |
| Local cap would be exceeded | `CapExceeded(requested, cap)` | Wait for outbound burns to free headroom. With bridge-only issuance after genesis this is reachable only on a chain whose genesis supply already sits near the cap |

There is **no deadline on minting**. A certificate that expired or was invalidated by a validator
rotation is simply reissued, for the same transfer ID and the same evidence, for as long as it takes.

What to do when the mint reverts, by error:

```mermaid
flowchart LR
    M["mintFromBurn reverts"] --> W{"which error?"}
    W -->|BridgeMintingPaused| P1["unpauseBridge, then retry"]
    W -->|BridgeMintAmountTooHigh| P4["raise the limit, then retry"]
    W -->|MinimumRecipientAmountNotMet| P5["lower the bridge fee, then retry"]
    W -->|CapExceeded| P6["wait for outbound burns, then retry"]
    W -->|AccessControlUnauthorizedAccount| P7["re-appoint the minter, then retry"]
    W -->|InvalidCertificate| P8["reissue the certificate, then retry"]
    W -->|SourceBurnAlreadyMinted| P9(["permanent: two transfer IDs were attested against one burn"])
```

### 7.6 `refundDeposit` (source)

| Condition | Revert |
|---|---|
| Wrong chain | `WrongChain` |
| Deposit not `Locked` (never locked, processing, or terminal) | `InvalidState` |
| `now < refundAfter` | `InvalidDeadline` |

Anyone may call it. The funds always go to the depositor, never to the caller. The token supply is
unchanged: a refund is a transfer, not a burn.

### 7.7 `cancelProcessing` (source)

Same as refund, except the deposit must be `Processing` and `now >= burnBefore`. The event is
`TransferRefunded(..., wasProcessing = true)` and the terminal status is `Cancelled`, so a consumer
can tell an aborted-after-registration transfer from one that was never registered.

Because `burnTransfer` requires `now < burnBefore` and `cancelProcessing` requires `now >=
burnBefore`, exactly one of them is possible at any moment. There is no block in which both a burn
and a cancellation could succeed.

### 7.8 `cancelRegistration` (destination)

| Condition | Revert |
|---|---|
| Wrong chain | `WrongChain` |
| Transfer not addressed to this route | `InvalidTransfer` |
| Invalid refund receipt | `InvalidReceipt` |
| Registry not `AwaitingBurn` | `InvalidState` |
| `now < burnBefore` | `InvalidDeadline` |
| Certificate not valid for both groups | `InvalidCertificate` / `InvalidSignature` |

Waiting until `burnBefore` makes source cancellation and destination cancellation mutually
exclusive with a burn: once the destination may cancel, the source can no longer burn. A minted
registry can never be cancelled, and a cancelled one can never be minted or re-registered.

### 7.9 `setCounterpart` (either chain, once)

Configuration rather than a transfer step, but it is where the chain registry first matters:

| Condition | Revert |
|---|---|
| Caller without `DEFAULT_ADMIN_ROLE` on the bridge | `AccessControlUnauthorizedAccount` |
| Wrong chain | `WrongChain` |
| Counterpart already set | `InvalidConfiguration` |
| Counterpart chain not registered on the local token, or `remoteBridge` or `remoteToken` not a well-formed party for its registered type | `InvalidConfiguration` |

The bridge reads the counterpart's type from the token's `getChainType` and stores it as
`counterpartChainType`; an unregistered chain has type `0`, for which no party is valid, so
registration must precede pairing. On success it emits `CounterpartConfigured(bridge, token,
chainType)`. The order of deployment is therefore: tokens; `proposeChain` and `proposeBridgeMinter`
(at the bridge's predicted address) on each token; bridges; two days later `activateChain`;
`setCounterpart`; `activateBridgeMinter`. This is the only time the bridge consults the registry; a
registration is permanent, so what it learned here stays true.

## 8. Cross-cutting edge cases

**No token pause or blacklist.** The token has neither, so locks, burns, refunds and cancellations
can never be frozen at the token, and a depositor's escrow is always refundable once its deadline
passes. The only token-level stop is the bridge-mint pause below.

**Bridge pause on the destination.** Only `mintForBridge` is stopped. Outbound burns on that chain
continue, because `pauseBridge` halts issuance and a burn cannot inflate anything. Inbound transfers
accumulate in `AwaitingBurn` with their burns already done, and settle after `unpauseBridge`.

**Where route policy lives.** The token's chain registry holds facts only, a counterpart's ID and
the layout of its accounts, and a registration is permanent. Whether a route is open, paused or
closed is decided by the bridge that operates it and by its validators: nothing moves on a route
without their attestations, so withholding them is the finest-grained stop there is. The token's
stops are coarser: `pauseBridge` halts every inbound mint on that chain, and `clearBridgeMinter()`
both directions.

**Validator rotation.** Rotation is delayed like minter appointment: `proposeValidators(config)` by the
administrator, then `activateValidators()` by anyone after the bridge's fixed 2-day `CONFIG_DELAY` and
within its 7-day `PROPOSAL_WINDOW`; the administrator or a holder of the bridge's `GUARDIAN_ROLE` can
cancel it (`cancelValidatorProposal`), and an administrator handover voids it and strips `GUARDIAN_ROLE` from the
outgoing administrator. Activation increments the epoch. Every unconsumed certificate on
that bridge becomes `InvalidCertificate`. No transfer state changes; validators reissue under the new
epoch. A transfer burned under epoch 1 mints fine under epoch 2.

**Certificate expiry.** `validUntil` bounds how long a relayer can hold a certificate. Expired ones
are reissued. This is a liveness convenience for validators, not a transfer deadline.

**Replacing or clearing the bridge minter on the token.** The old bridge loses the minter role and its
fee exemption. On that chain: inbound mints revert until a minter is appointed; outbound burns revert
too, so `Processing` deposits wait for `burnBefore` and are cancelled with a refund; locks still
work but now pay the transfer fee. Transfers already burned elsewhere and addressed to the old bridge
can no longer be minted by it. They are minted by the bridge that replaces it; see
[Replacing a bridge](#replacing-a-bridge). After `clearBridgeMinter` with no successor they wait
until a successor is appointed.

<a id="replacing-a-bridge"></a>
**Replacing a bridge.** A bridge is paired for good, so a new bridge on one chain comes with a new
bridge on the other. A new bridge is deployed knowing the one it replaces: `predecessor` and
`predecessorCounterpart`, the old bridge on its own chain and the bridge that one was paired with
(`BRIDGE_PREDECESSOR` and `BRIDGE_PREDECESSOR_COUNTERPART` for the deployment script, both as
32-byte parties). Once the token's administrator has appointed it:

- a transfer that was burned on the paired chain for the old bridge is minted by the new one with
  `mintInherited(transfer, evidence, certificate)`, where both validator groups **of the new bridge**
  sign `BURN_FINALIZED` for the transfer's unchanged ID under the new bridge's domain;
- the token mints a transfer ID once, whichever bridge asks, so neither bridge can mint it twice;
- the old bridge and its validators have no power left; what is locked in it is refunded after its
  deadline, less the transfer fee if one is set, as described above;
- `mintInherited` takes only transfers from `predecessorCounterpart` to `predecessor`. A bridge
  inherits from one bridge, so let everything on its way to an earlier one arrive before replacing a
  bridge a second time.

Validators of the new bridge must check such a burn on the **old** source bridge, and that the old
destination bridge has not minted the transfer.

**Lowering `maxBridgeMintAmount`.** Strands every already-burned transfer above the new value until it
is raised again, and raising it for one raises it for all. Stop new locks, let in-flight transfers
settle, then lower it. Raising is always safe.

**Raising the bridge fee.** Strands every burned transfer whose `minimumRecipientAmount` is above the
new net. Lower it again, or accept that those transfers wait.

**The local cap on the genesis chain.** The token has no mint after deployment; supply is created
once by the constructor's genesis mint and otherwise only by the bridge. A genesis chain that minted
the full cap has no headroom until tokens bridge out, so inbound mints there can only return supply
that previously left, and `CapExceeded` signals a reconciliation problem rather than a capacity one.

**Same source burn under two transfer IDs.** A registry can be opened for a transfer that never
happened if group A signs for it. Minting it against an already-used burn receipt fails at the token
with `SourceBurnAlreadyMinted` regardless of what the certificate says; the registry stays open and
nothing is minted. This is the one place where the token catches a validator-level double
attestation on its own.

**One burn attested to two destination chains.** Not detectable by either destination token: each
sees the burn once. Only a global monitor summing `totalSupply` across chains against the schedule
can catch it. Name that monitor in the runbook; the contracts cannot provide it.

**Chain IDs above 64 bits.** The token receives the source chain ID as `uint64`, so a transfer from
a chain whose ID does not fit could register and burn but never mint. Both bridges refuse
construction when either their own chain ID or the counterpart's exceeds that range. Every
production chain fits; the guard turns a hypothetical permanent strand into a deployment error.

**Wrong chain.** Every bridge function is guarded by `onLocalChain`. After a chain fork, the bridge
on the fork with the other chain ID is inert.

**Reentrancy.** Lock, burn, mint, refund and cancelProcessing are `nonReentrant`. The token is trusted
code, but the guard costs little and makes the state updates before external calls irrelevant to
reason about.

**Tokens sent directly to a bridge.** Only `lockForBridge` creates escrow. Tokens that reach a bridge
by a plain transfer are not escrow and no transfer will ever release them, so the bridge
administrator can return the amount above `totalLocked` with `recoverExcess`. The escrow is
unreachable from it: the amount is computed as balance minus `totalLocked`, never supplied.

**Dust.** A transfer small enough that the bridge fee rounds to zero mints in full with no treasury
leg and no `BridgeFeeCollected`.

**Relayer.** Anyone can relay any certificate. A relayer cannot alter the recipient, the amount or the
evidence, because all of them are inside the signed digest or the transfer ID. `registeredBy` is a
record, not a permission.

**Deadlines chosen badly.** A `refundAfter` too close leaves no time to register and process; the
depositor refunds and tries again. A `burnBefore` too close makes the burn miss its window and the
deposit is cancelled and refunded. Neither loses funds. Deadlines far in the future lock the
depositor's funds for that long if nothing happens. Validators should refuse to attest windows too
short for finality; the contracts do not judge them.

## 9. Events and reconciliation

Bridge events, all keyed by transfer ID:

| Event | Chain | When |
|---|---|---|
| `TransferLocked(id, transfer)` | source | lock |
| `TransferRegistered(id, relayer, lockReceipt)` | destination | registration |
| `TransferProcessing(id, registryReceipt)` | source | processing |
| `TransferBurned(id, amount, supplyAfterBurn, registryReceiptHash)` | source | burn |
| `TransferMinted(id, recipient, gross, net, fee, evidence)` | destination | mint |
| `TransferRefunded(id, depositor, amount, wasProcessing)` | source | refund or cancellation |
| `RegistryCancelled(id, refundReceipt)` | destination | registry cancellation |
| `CounterpartConfigured(bridge, token, chainType)`, `ValidatorsConfigured`, `RemoteSupplyUpdated` | either | configuration and supply checkpoints; the counterpart parties are `bytes32` and `chainType` is the `ChainTypes` constant read from the token |

Token events that carry bridge provenance:

| Event | Chain | Pairs with |
|---|---|---|
| `BridgeBurn(id, bridge, destinationChainId, amount)` | source | `TransferBurned` in the same transaction; `BridgeMint` with the same `id` on the destination |
| `BridgeMint(id, sourceChainId, sourceBurnReference, sourceBurnIndex, recipient, gross, net)` | destination | `TransferMinted` in the same transaction; `BridgeBurn` with the same `id` on the source, `gross == amount` |
| `BridgeFeeCollected(id, recipient, treasury, gross, fee)` | destination | emitted only when `fee > 0`, before `BridgeMint` |

`BridgeBurn` indexes `id`, `bridge` and `destinationChainId`; `BridgeMint` indexes `id`,
`sourceChainId` and `recipient`. The burn reference is **not** indexed: to find the mint for a known
source burn, compute `computeSourceBurnId(sourceChainId, sourceBurnReference, sourceBurnIndex)`,
read the transfer ID from `bridgeMintTransferIdsBySourceBurn`, and filter `BridgeMint` by that `id`.

Token events for the chain registry, on either chain:

| Event | When |
|---|---|
| `ChainProposed(chainId, chainType, readyAt)` | `proposeChain`; a chain will be registrable from `readyAt` |
| `ChainRegistered(chainId, chainType)` | `activateChain`; once per chain ID, since a registration is permanent |

A reconciliation job needs only token logs: every `BridgeBurn` on chain S with `destinationChainId
== D` must have exactly one `BridgeMint` with the same `id` and `sourceChainId == S` on chain D, with
`gross == amount`. A burned transfer can never be refunded, so a `BridgeBurn` without a matching
`BridgeMint` is either in flight or stranded, and the destination's revert reason says which. A
`BridgeMint` without a `BridgeBurn` is an unbacked mint and an incident. The bridge's
`TransferBurned` and `TransferMinted` add the receipts and supply snapshots and must agree with the
token events one to one. For a non-EVM counterpart the matching burn is read from that chain by its
own tooling; the `sourceBurnReference` in `BridgeMint` identifies it as described in 3.2.

Every local supply change on a chain is attributable from that chain's token logs alone: `GenesisMint`
for the one-time deployment issuance, `BridgeMint` and `BridgeFeeCollected` for inbound settlement,
`BridgeBurn` for outbound burns, and any remaining `Transfer` to the zero address is a holder burn.

## 10. Accounting

Per bridge: `totalLocked` is the outstanding escrow, `totalBurned` and `totalRefunded` are cumulative
exits from escrow, `totalMinted` is cumulative inbound issuance. `balanceOf(bridge) >= totalLocked`
always, with equality when nothing else was ever sent to the bridge.

Across a route, assuming honest quorums (the token has no issuance after genesis other than the bridge):

```
S.totalSupply + D.totalSupply + (burns on S not yet minted on D) + (burns on D not yet minted on S)
    = genesis supply
```

Escrowed tokens are inside the source `totalSupply`; do not add them again. `reportRemoteSupply`
stores a dual-attested snapshot of the counterpart's supply for consumers; it never authorizes
anything and can lag arbitrarily.

## 11. Operating a stuck transfer

Find the transfer's status on both chains, then:

```mermaid
flowchart TD
    S{"Source deposit status?"}
    S -->|Locked| L{"Destination registry?"}
    L -->|None| L1{"now before refundAfter?"}
    L1 -->|yes| REG["registerTransfer<br/>LOCK_FINALIZED, group A"]
    L1 -->|no| REF["refundDeposit<br/>anyone"]
    L -->|AwaitingBurn| L2{"now before refundAfter?"}
    L2 -->|yes| PROC["markProcessing<br/>REGISTRY_FINALIZED, group A"]
    L2 -->|no| REF
    S -->|Processing| P{"now before burnBefore?"}
    P -->|yes and the preimage is known| BURN["burnTransfer<br/>AUTHORIZE_BURN, group B"]
    P -->|yes but no preimage yet| WAITP["wait for the depositor"]
    P -->|no| CAN["cancelProcessing<br/>anyone"]
    S -->|Burned| BD{"Destination registry?"}
    BD -->|AwaitingBurn| MINT["mintFromBurn<br/>BURN_FINALIZED, groups A and B<br/>no deadline"]
    BD -->|Minted| DONE(["complete"])
    BD -->|None or Cancelled| ANOM(["impossible: investigate the validators"])
    S -->|Refunded or Cancelled| RD{"Destination registry?"}
    RD -->|AwaitingBurn and now at or past burnBefore| CR["cancelRegistration<br/>REFUND_FINALIZED, groups A and B"]
    RD -->|AwaitingBurn and now before burnBefore| WAITC["wait until burnBefore"]
    RD -->|None or Cancelled| DONE
    RD -->|Minted| ANOM
```

| Source | Destination | Situation | Action |
|---|---|---|---|
| Locked | None | Not yet registered | Register if `now < refundAfter`; otherwise refund |
| Locked | AwaitingBurn | Registered, not processed | Process if `now < refundAfter`; otherwise refund, and cancel the registry after `burnBefore` for bookkeeping |
| Processing | AwaitingBurn | Waiting for the burn | Burn if `now < burnBefore` and the preimage is available; otherwise cancel on both sides after `burnBefore` |
| Processing | AwaitingBurn, but the burn reverts | See the revert | Missing minter role: re-appoint, or cancel after `burnBefore`. Wrong preimage: only the depositor can fix it |
| Burned | AwaitingBurn | Waiting for the mint | Mint. If the mint reverts, use the table in 7.5; every cause except `SourceBurnAlreadyMinted` and a `ChainNotRegistered` misconfiguration is reversible by the token administrator or by waiting |
| Burned | Minted | Complete | Nothing |
| Refunded or Cancelled | AwaitingBurn | Aborted on the source | Optionally `cancelRegistration` after `burnBefore` |
| Refunded or Cancelled | None | Aborted before registration | Nothing |
| Burned | Cancelled | **Should be impossible** | Cancellation needs both groups to attest a source refund that cannot exist for a burned deposit; investigate the validators |

Incident controls and their blast radius:

- `pauseBridge` on the destination token: stops inbound mints only; in-flight transfers wait.
- Stopping a single route: no token-level control does that, and none is needed. The route's
  validators are the stop, since nothing moves without their attestations; `pauseBridge` and
  `clearBridgeMinter()` are the chain-wide alternatives.
- `proposeValidators` / `activateValidators`: rotation takes effect 2 days after the proposal; on
  activation it voids outstanding certificates; no transfer state changes. A rotation nobody expected
  is the signature of an administrator compromise: the guardian cancels it with
  `cancelValidatorProposal`.
- `clearBridgeMinter()`: stops both directions on that chain; processing deposits become cancellable;
  transfers already burned toward that bridge are stranded permanently. Drain first.
- Recovering from a compromised bridge pauser: batch the revoke and `unpauseBridge` in one Timelock
  operation, or the pauser re-pauses in the next block.

## 12. Where each claim is tested

| Behaviour | Test |
|---|---|
| Every event of the happy path, in order, with exact arguments, both chains and the token record | `InterledgerBridgeFlow.t.sol::testHappyPathEmitsEveryBridgeAndTokenEventInOrder` |
| Bridge fee split, `BridgeFeeCollected`, dust rounding to zero | `...Flow::testMintWithBridgeFeeEmitsBridgeFeeCollectedAndSplitsTheGrossExactly`, `testDustTransferUnderAFeeMintsInFullWithoutAFeeEvent` |
| Reverse direction, swapped chain IDs | `...Flow::testReverseDirectionSwapsTheChainIdsInTheTokenEvents` |
| Burn-to-mint reconciliation from token logs alone | `...Flow::testTokenBurnAndMintEventsReconcileOneToOneByTransferId` |
| Refund events, third-party caller, finality, late registration refused | `...Flow::testRefundEmitsTransferRefundedReturnsFundsToTheDepositorAndIsFinal` |
| Cancellation at `burnBefore`, destination mirror, group A alone refused, finality | `...Flow::testCancelProcessingEmitsTransferRefundedAndTheDestinationMirrorsItWithRegistryCancelled` |
| Completed transfer is terminal on both sides | `...Flow::testCompletedTransferCannotBeRefundedCancelledOrMintedAgain` |
| Stranded by bridge pause or limit; recovery with the same certificate | `...Flow::testMintIsStrandedWhile...` (two tests) |
| Same source burn under a different transfer ID | `...Flow::testTheSameSourceBurnCannotBeMintedTwiceUnderADifferentTransferId` |
| Refund versus process at exactly `refundAfter` | `InterledgerBridge.t.sol::testRefundWinsAtExactDeadlineAndCannotProcessAfterwards` |
| Burn versus cancel at exactly `burnBefore`; processing blocks refund | `...Bridge::testCancellationWinsAtBurnDeadlineAndMirrorsRegistry`, `testProcessingBlocksOrdinaryRefund` |
| Burn rollback on a failed token call; mint retry after bridge pause, expiry and rotation | `...Bridge::testBurnFailureRollsBackStatusAndCounters`, `testMintFailureCanRetryAfterCertificateExpiryAndValidatorRotation` |
| Replay at every stage | `...Bridge::testReplayRejectedForRegisterProcessBurnAndMint` |
| Certificates: groups, domains, sorting, duplicates, stage separation | `...Bridge::testMintRequiresBothGroupsAndNotJustBurnOperator`, `testLockSignaturesCannotAuthorizeMint`, `testBurnAuthorizationCannotAuthorizeMint`, `testWrongDomainAndTamperedReceiptAreRejected`, `testDuplicateAndUnsortedSignaturesRejected`, `testGroupsCannotSubstituteForEachOther` |
| Appointed bridge is fee-exempt; unappointed bridge is charged on lock and refund | `...Bridge::testAppointedBridgeIsFeeExemptSoTheBridgeFeeIsTheOnlyCharge`, `testUnappointedBridgeIsChargedOnLockAndOnRefund` |
| `minimumReceived` and `minimumRecipientAmount` | `...Bridge::testMinimumReceivedProtectsAgainstSourceFeeChanges`, `testMinimumRecipientAmountProtectsAgainstBridgeFeeChanges` |
| Clearing the source minter blocks the burn and leaves the transfer refundable | `...Bridge::testClearingTheSourceBridgeMinterBlocksBurnAndLeavesTheTransferRefundable` |
| Log index overflow, cap exhaustion, refund after a failed token transfer, wrong route | `...Bridge::testBurnReceiptLogIndexOverflowCannotMintAndCanRetry`, `testMintCapFailurePreservesRetry`, `testRefundTokenFailureRollsBackAndCanRetry`, `testWrongRouteAndMissingReceiptRejected` |
| Transfer ID commits to every field | `...Bridge::testTransferIdentityCommitsToEveryField` |
| No token pause or blacklist can freeze escrow; admin-controlled validators can mint unbacked supply; fee or minter changes strand burned transfers | `AuditPoC.t.sol` |
| Constructor and configuration rejections, wrong chain, lock argument validation | `InterledgerBridgeCoverage.t.sol` |
| Randomized lifecycle outcomes and stateful supply and escrow invariants | `InterledgerBridge.t.sol::testFuzzSupplyConservation`, `InterledgerBridgeInvariant.t.sol` |
| Token-side guards on `mintForBridge` and `burnForBridge` | `FortisNetToken.t.sol`, `FortisNetTokenSecurity.t.sol`, `FortisNetTokenAccess.t.sol` |
