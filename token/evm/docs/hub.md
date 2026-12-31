# The XFN hub: design, operation and every failure

The hub lets XFN move between any two chains. One contract on one EVM chain, `InterledgerHub`, has a route to every
other chain. XFN that goes from Solana to Cardano goes from Solana to the hub, and from the hub to Cardano.

This document is for whoever deploys, governs, validates, relays, audits or integrates the hub. It explains what the
hub does, what each participant has to do, what can go wrong, and what happens then.

| If you | Read |
| --- | --- |
| want the idea | [1](#1-the-idea), [2](#2-the-parts) |
| build a wallet | [4](#4-sending-xfn-across-the-hub), [5](#5-orders-and-the-forwarder), [10](#10-for-wallets) |
| write the validator or relayer | [3](#3-one-transfer-step-by-step), [8](#8-for-validators), [9](#9-for-relayers) |
| govern or deploy it | [6](#6-what-protects-the-supply), [7](#7-governance), [11](#11-choosing-the-hubs-chain), [12](#12-putting-it-into-operation) |
| are on call | [13](#13-when-something-goes-wrong), [14](#14-monitoring) |
| audit it | [6](#6-what-protects-the-supply), [15](#15-trust-and-known-limits), [16](#16-tests) |

[`bridge.md`](bridge.md) describes a single pair of bridges and [the protocol](../../protocol/README.md) the hashes and
signatures. Both apply to every route of the hub.

## 1. The idea

Each chain's token accepts one bridge, and each bridge is paired with one bridge on one other chain. With pairs alone,
one chain can therefore connect to one other. The hub is a bridge that has many pairs at once:

```mermaid
flowchart LR
    SOL["Solana<br/>bridge"] <--> HUB
    ALG["Algorand<br/>bridge"] <--> HUB
    STE["Stellar<br/>bridge"] <--> HUB
    XRP["XRP Ledger<br/>issuer"] <--> HUB
    HUB(["InterledgerHub<br/>on one EVM chain"])
    HUB <--> CAR["Cardano<br/>bridge"]
    HUB <--> HED["Hedera<br/>bridge"]
    HUB <--> EV1["Another EVM chain<br/>InterledgerBridge"]
    HUB <--> EV2["Another EVM chain<br/>InterledgerBridge"]
```

- **The other chains need no change.** The hub speaks version 1 of the protocol. To a bridge on another chain it looks
  exactly like an `InterledgerBridge`.
- **The live XFN token needs no change.** Its administrator appoints the hub as the bridge minter, as it would a bridge.
- **A new chain is one more route.** Nothing changes for the chains that are connected already.

XFN is never held in reserve for another chain. It is burned where it leaves and minted where it arrives.

## 2. The parts

| Part | Where | What it does |
| --- | --- | --- |
| [`InterledgerHub`](../src/InterledgerHub.sol) | The hub's chain | Locks, burns and mints XFN for all routes. The only contract the token lets mint |
| [`HubForwarder`](../src/HubForwarder.sol) | The hub's chain | Sends arriving XFN on to a third chain. Has no power over anyone's XFN |
| `FortisNetToken` | The hub's chain | XFN itself. Refuses a second mint of the same burn, whatever the hub says |
| A bridge | Every other chain | The far end of a route. Paired with the hub's address for good |
| Validators | Off chain | Two groups for each route. They look at both chains and sign what they see |
| Relayers | Off chain | Carry signatures to the contracts and pay the fees. Anyone can be one |

**A route** is one bridge on one other chain. Its ID is `keccak256(abi.encode(chainId, bridge))`. Each route has its own
validators, its own validator epoch and its own pause.

**A chain's account** belongs to the chain, whatever route leads to it: how much XFN can exist there, and how much may
arrive from there in a day.

## 3. One transfer, step by step

A transfer between the hub and another chain has five steps. "Source" is where the XFN leaves, "destination" where it
arrives. Either one can be the hub.

```mermaid
sequenceDiagram
    autonumber
    participant S as Sender
    participant SRC as Source bridge
    participant V as Validators of the route
    participant DST as Destination bridge
    S->>SRC: lock XFN (recipient, amount, hashlock, deadlines)
    V->>DST: group A: the lock is final. Register
    V->>SRC: group A: the registration is final. Mark as processing
    S->>V: the secret
    V->>SRC: group B: permission to burn. Burn, with the secret
    V->>DST: groups A and B: the burn is final. Mint
```

| Step | On the hub, if XFN leaves it | On the hub, if XFN arrives | Signatures | Until |
| --- | --- | --- | --- | --- |
| 1 | `lockForBridge` | | The sender's transaction | |
| 2 | | `registerTransfer` | A, `LOCK_FINALIZED` | `refundAfter` |
| 3 | `markProcessing` | | A, `REGISTRY_FINALIZED` | `refundAfter` |
| 4 | `burnTransfer` | | B, `AUTHORIZE_BURN`, and the secret | `burnBefore` |
| 5 | | `mintFromBurn` | A and B, `BURN_FINALIZED` | No deadline |

If a step does not happen in time, the source returns the XFN:

- not processed by `refundAfter`: anyone calls `refundDeposit`;
- processed but not burned by `burnBefore`: anyone calls `cancelProcessing`, and with signatures of both groups
  (`REFUND_FINALIZED`) `cancelRegistration` closes the record at the destination.

**Before the burn, the XFN comes back to the sender. After the burn, it can be minted, without a deadline.** A mint can be
refused for a while: the route is paused, the daily limit is used up, or governance lowered a limit below the amount. It
succeeds once that has changed.

The differences from `InterledgerBridge` for somebody who calls the contract:

| | `InterledgerBridge` | `InterledgerHub` |
| --- | --- | --- |
| `lockForBridge` | No chain, `minimumReceived` | First argument is the destination's chain ID. No `minimumReceived`: the hub always receives the full amount, or refuses |
| Reading a deposit | `getTransfer`, `deposits` | `getDeposit`: status, receipt hash and transfer at once |
| Reading a registration | `getRegistry` | `registries`: the status. The receipts are in the events |
| Validator epoch | `validatorEpoch()` | `getRoute(routeId).epoch` |
| Administration | OpenZeppelin roles | `admin` and `guardian` |

The other functions and all events of a transfer are the same.

## 4. Sending XFN across the hub

There are three cases.

| From | To | What the sender does |
| --- | --- | --- |
| The hub's chain | Any chain | `lockForBridge` on the hub, with the recipient on that chain |
| Any chain | The hub's chain | Locks on that chain's bridge, with an address on the hub's chain as the recipient |
| Any chain | Any third chain | Locks on that chain's bridge, with **an order's address** as the recipient |

The third case is two transfers. The sender does one thing, on the chain they are on:

```mermaid
sequenceDiagram
    autonumber
    participant W as Sender's wallet
    participant A as Bridge on chain A
    participant H as Hub
    participant F as Forwarder
    participant B as Bridge on chain B
    W->>W: make an order and compute its address
    W->>A: lock, with the order's address as the recipient
    Note over A,H: First transfer, steps 2 to 5. The sender reveals the secret once
    H->>F: XFN is minted to the order's address
    Note over F: Anyone calls forward(order)
    F->>H: lockForBridge(chain B, final recipient, ...)
    Note over H,B: Second transfer, steps 2 to 5, with the same secret
    B->>B: XFN is minted to the final recipient
```

**Fees.** Two mints happen, so the bridge fee of the hub's token and that of the last chain both apply, each at most
2%. Both are 0 by default. The hub itself takes none, and no transfer fee applies on the way through it.

**Time.** Validators wait until a block is final. A transfer waits twice for its source and once for its destination,
so with `F(x)` for the time chain `x` needs, the whole way takes about

```text
2·F(A) + 3·F(hub) + F(B)
```

plus the time the relayer needs. The hub's own finality counts three times, which matters most when
[choosing its chain](#11-choosing-the-hubs-chain).

## 5. Orders and the forwarder

An order says where XFN goes after it has arrived on the hub:

| Field | Meaning |
| --- | --- |
| `destinationChainId` | The last chain |
| `recipient` | The final recipient, as 32 bytes in that chain's encoding |
| `minimumAmount` | Least XFN to send on. Set it to the first transfer's `minimumRecipientAmount` |
| `minimumRecipientAmount` | Least the final recipient accepts after the last chain's bridge fee |
| `hashlock` | For the second transfer. Normally the same as the first one's |
| `refundWindow`, `burnWindow` | Seconds from forwarding to the second transfer's deadlines. At most 30 days |
| `owner` | An address on the hub's chain that gets the XFN if it cannot go on |
| `salt` | Random. Use a new one for each transfer |

**Why it is safe.** An order's address is the address of a contract that does not exist yet. That address is computed
from every field of the order, this chain and the forwarder. The first bridge puts it into the transfer ID, which the
validators sign. So nobody can change where the XFN goes: a changed order has another address, and nothing is there. The
forwarder creates the contract when it is needed, and that contract can do two things only: lock its XFN on the hub as
the order says, or give it to the owner.

**Who may do what:**

| | Before it was forwarded | After |
| --- | --- | --- |
| `forward` | Anyone | The owner only |
| `release`, which pays the owner | The owner only | Anyone |

- Anyone may forward, so a relayer needs no permission and the sender no gas on the hub's chain.
- Only once, because otherwise somebody could lock returned XFN again and again and keep it from the owner.
- Afterwards anyone may release, so an owner without gas gets returned XFN too.
- Before that only the owner may release, because otherwise anyone could stop every order halfway.

**If the second transfer fails,** its refund goes to the order's address, because that is its sender. From there it goes
to the owner. It does not go back to the first chain by itself: the owner has XFN on the hub's chain and decides.

**The secret.** With the same hashlock in both transfers, the burn of the first one makes the secret public. Anyone can
then use it for the second. That is intended: the sender agreed to the whole way at once. The second burn still needs
group B of its route. A sender who wants to decide again before the second burn uses another secret, and has to be there
to reveal it.

**What the sender must know:** `owner` has to be an address the sender controls on the hub's chain. A wallet such as
FortisWallet has one for the same seed phrase. An address at an exchange must never be the owner.

## 6. What protects the supply

The hub connects chains that need not trust each other. Whatever happens on one chain must not reach the others. These are
the layers, from the outside in.

**1. Two groups for each route.** Group A alone can move a transfer forward. Nothing is minted without a quorum of both
groups. One honest group is enough to prevent a false mint.

**2. Routes are separate.** A certificate counts only for the route the transfer came by, with that route's validators and
epoch. Validators of the XRP Ledger's route can attest nothing about Solana.

**3. A chain cannot send back more XFN than it has.** This is the most important rule, and only a hub can have it. For
each chain the hub counts:

```text
supply(chain) = what governance declared   (XFN created there without the hub, such as a genesis supply)
              + what the hub burned towards it
              - what came back from it
```

A transfer above that is refused with `SupplyExceeded`. So even if every validator of a route lies, or the whole other
chain is taken over, the attacker can take at most what that chain had. A chain that started with 10 million XFN and
received 3 million can cause a loss of 13 million, not 2 billion.

**4. A daily limit.** What arrives from a chain, less what leaves for it, is limited. The limit fills up again evenly over
24 hours. So after a quiet day the whole limit can arrive at once, and as much again during the next 24 hours: at most
**twice the limit in any 24 hours**. A larger theft takes days, which leaves time to pause the route. What leaves refills it, so that nobody
can block a chain by sending the same XFN to and fro.

**5. The token's own limits.** One mint is at most `getMaxBridgeMintAmount`, a source burn is minted once, and all bridge
minting can be paused.

**6. The total.** The hub never lets governance declare more than two billion XFN on all chains together:

```text
hub token's totalSupply + remoteSupply <= 2,000,000,000 XFN
```

`remoteSupply` is the sum over all chains. Transfers keep the left side constant, so the total can be read on one chain, at
any time, without trusting anyone.

`supply(chain)` is an upper bound. It can be higher than what really exists there, because holders can burn XFN
themselves and because XFN that is on its way counts for its destination. It is never lower, as long as the declared supply
is right.

**What the hub refuses early.** Registration is the last step before the source burns. So `registerTransfer` already
refuses what the mint would refuse: more than the chain's supply, more than its daily limit, or more than the token mints
at once. The sender then gets a refund, instead of waiting for governance.

All this assumes that the hub is the only way between the other chains. [7.5](#75-connecting-chains-directly) says what
changes if it is not.

### An example

The hub's chain and Algorand start with 100 million and 10 million XFN. Cardano starts with none. The daily limit of
Algorand's account is 1 million, and there are no bridge fees.

| What happens | Hub token's `totalSupply` | `supply` of Algorand | `supply` of Cardano | Sum |
| --- | --- | --- | --- | --- |
| Both routes are open, 10 million declared for Algorand | 100,000,000 | 10,000,000 | 0 | 110,000,000 |
| 400,000 XFN burned on Algorand and minted on the hub | 100,400,000 | 9,600,000 | 0 | 110,000,000 |
| The forwarder locks them for Cardano | 100,400,000 | 9,600,000 | 0 | 110,000,000 |
| The hub burns them, and Cardano mints them | 100,000,000 | 9,600,000 | 400,000 | 110,000,000 |

Algorand has 600,000 of its daily limit left, and has all of it again after 9.6 hours. If someone now took over all
validators of Cardano's route, they could bring back 400,000 XFN and no more.

## 7. Governance

Two accounts have power over the hub.

| | `admin` | `guardian` |
| --- | --- | --- |
| Should be | A Timelock that a multisig controls | Another multisig that can act within minutes |
| Pause a route, cancel a proposal | Yes | Yes |
| Resume a route, lower a limit or a supply, recover XFN sent by mistake | Yes | No |
| Propose routes, validators, limits, an administrator | Yes | No |
| Take locked XFN, mint, change a transfer | No | No |

**Changes to routes, validators, limits and the administrator wait two days.** The administrator proposes it, `Proposed` shows it in full, and after two days
anyone can activate it with the same arguments. After seven more days it expires. The guardian can cancel it at any time.

| Change | Functions | Slot for `cancelProposal` |
| --- | --- | --- |
| Open a route, or replace a chain's bridge | `proposeRoute`, `activateRoute` | `routeSlot(chainId)` |
| New validators for a route | `proposeValidators`, `activateValidators` | `validatorsSlot(routeId)` |
| Another daily limit, or more declared supply | `proposeLimits`, `activateLimits` | `limitsSlot(chainId)` |
| Another administrator | `proposeAdmin`, `activateAdmin`, which only the new one can call | `ADMIN_SLOT` |

There is one proposal for each slot. A new one replaces the old one and starts the two days again. A change of
administrator voids all of them.

**These act at once,** because they make things safer: `pauseRoute`, `cancelProposal`, `lowerDailyLimit` and
`lowerSupply`. The last two also drop a waiting `proposeLimits` for that chain. Do not lower either below a transfer that is
under way: if its XFN is burned already, it waits until the amount is raised again, which takes two days.

**These act at once too, and need care:** `unpauseRoute`, `setGuardian` and `recoverExcess`. The hub adds no delay to them. An
administrator that is a plain multisig or a single key could therefore replace the guardian before it makes a proposal.
**This is why the administrator has to be a Timelock,** which delays these calls as well.

### 7.1 Opening a route

1. On the hub's token, `proposeChain(chainId, chainType)`, and `activateChain` two days later. Chain IDs and types are in
   [the protocol](../../protocol/README.md#chain-ids).
2. On the other chain, deploy the bridge, with the hub's chain as its other chain. Register the hub's chain on that
   chain's token with type 1 and appoint the bridge.
3. Read the other token's total supply there, from a final block. That is `addedSupply`.
4. `proposeRoute` on the hub. During the two days, somebody other than the proposer compares the bridge, the token, the
   validators and the supply with the other chain. **The hub cannot check any of them.**
5. `activateRoute`, and pair the other bridge with the hub: its address, and the address of the hub's token, both as 32 bytes.
6. Send a small amount both ways before announcing anything.

`route()` in [the deployment script](../script/DeployInterledgerHub.s.sol) prints the calls for step 4 and 5.

**`addedSupply` is added, not set.** Declare each XFN once: the genesis supply when the first route to the chain opens, and 0 in
every later proposal, unless XFN was created there in another way. Too high weakens protection 3. Too low makes honest
transfers fail with `SupplyExceeded`, at registration, where the sender gets a refund. If in doubt, declare less. If it was too
high, `lowerSupply` takes the difference back at once.

### 7.2 Replacing a chain's bridge

Propose a route for the same chain with the new bridge. When it is activated:

- new transfers use the new route, and the old one accepts no registrations;
- transfers that were locked or registered before finish on the old route, with its validators;
- the chain's supply and what was used of its daily limit carry over.

Pause the old route when it is empty. If it is replaced because it was compromised, pause it first. A bridge that was
replaced cannot be used for a route again.

### 7.3 Changing validators

Change a route's validators with `proposeValidators`. Activation makes certificates of the old set void at once, because
they carry the old epoch. Transfers are not affected: the new validators sign their next step again. The other end of
the route has a validator set of its own, which is changed there.

### 7.4 Replacing the hub

Bridges on the other chains are paired with the hub's address for good. **A new hub therefore needs a new bridge on every
other chain.** Nothing in the hub can be upgraded, so it deserves an independent audit before it is used, and a cautious start.

To retire a hub: pause new transfers in the wallets, let everything under way finish, and only then appoint another
minter. After that the old hub can still refund, but not burn or mint.

### 7.5 Connecting chains directly

Two EVM chains can each have a hub, with a route from one to the other. A transfer between them then takes one step
instead of two, and does not depend on a third chain. Neither the token nor the protocol changes: to each hub, the other
one is a bridge like any other. Both hubs can have the same address, since every signature names the chain.

Bridges on chains without the EVM still have one connection each, so today this works between EVM chains only.

**What it costs is protection 3.** XFN can now go from A to B and from there to C. C sees more arrive from B than it ever sent
there, and cannot tell whether that is honest. `supply` is then no longer what a chain has, but a **credit**:

```text
supply(chain) on this hub = credit that governance gave + sent to that chain - arrived from it
```

- **It moves with the transfers.** What leaves one end adds as much credit there as it uses up at the other end when it arrives.
- **It limits a theft on each connection.** A chain that is taken over can use its credit on every chain it is connected to.
  With ten connections of 5 million XFN each, that is 50 million.
- **Honest traffic can use it up,** if more goes one way than comes back the same way. Transfers are then refused at
  registration with `SupplyExceeded`, and senders get refunds. Governance moves the credit back: `lowerSupply` at the end that
  has too much, at once, and `proposeLimits` at the other, in two days.

So choose the credit as the amount you could make good, but large enough for some days of traffic one way, and set an alarm
for when half of it is used. Do not declare the other chain's whole supply, as you would on a single hub.

`totalSupply + remoteSupply` of one hub is no longer the total of all chains. For that, add up `totalSupply` of every
token and what is burned but not minted yet. The comparison of `supply` with the other token's `totalSupply` in
[14](#14-monitoring) says nothing either.

Both ends need validators and a route of their own: do [7.1](#71-opening-a-route) once on each hub, with the other hub as the bridge.

## 8. For validators

A validator is a program with one key. It never trusts a relayer, a wallet or another validator. For every signature it
reads the facts itself, from its own node of each chain, at a block that is final there.

**For each route run two groups,** operated by different organisations, on different infrastructure. The same organisation
can validate several routes. Use a different key for each, or one theft affects all of them.

What to check before signing, where the hub is the destination or the source:

| Stage | Group | Check on the source | Check on the destination |
| --- | --- | --- | --- |
| `LOCK_FINALIZED` | A | The deposit exists, is locked, and its fields hash to the transfer ID. The lock is final | The transfer names this route, and enough time is left until `refundAfter` |
| `REGISTRY_FINALIZED` | A | The deposit is still locked | The registration of this ID is final and waits for the burn |
| `AUTHORIZE_BURN` | B | The deposit is processing, with the receipt hash that the signature names | The registration is final, for the same transfer, checked independently of group A. **The mint would succeed now:** route not paused, enough supply and daily limit, recipient can receive |
| `BURN_FINALIZED` | A, B | The burn of this ID is final, and the receipt is its own | |
| `REFUND_FINALIZED` | A, B | The refund of this ID is final | The registration still waits |

**Rules without exception:**

- Sign for the contract that will use the signature. The EIP-712 domain has that contract's address and chain. For the
  hub: name `FortisNet Interledger Bridge`, version `1`, the hub's chain ID, and the hub's address as `verifyingContract`.
- Use the epoch of the transfer's route, from `getRoute`. Epochs of different routes are independent.
- Never sign two different receipts for the same transfer and stage. The token refuses a second mint, but the attempt means
  that something is wrong: stop and call for help.
- Keep `validUntil` short, an hour or so. A new signature is cheap.
- Final means what [the protocol](../../protocol/README.md#receipts) says for each chain: `finalized` on Ethereum and Solana, not
  the newest block.

**Receipts of the hub** are those of an EVM chain: transaction hash, `logIndex` within the block, block number and hash. The
events are `TransferLocked`, `TransferRegistered`, `TransferBurned` and `TransferRefunded`.

**Transfers of orders** are ordinary ones. A validator need not know about the forwarder.

## 9. For relayers

A relayer watches both ends of every route, collects signatures and sends the next call. It can delay a transfer, but it
can neither change one nor take anything. Run at least two that do not depend on each other. Anyone else can step in.

For each transfer, by state:

| State | Do |
| --- | --- |
| Locked, not registered | Collect A for `LOCK_FINALIZED`, call `registerTransfer` at the destination |
| Registered, source still locked | Collect A for `REGISTRY_FINALIZED`, call `markProcessing` at the source |
| Processing, secret known | Collect B for `AUTHORIZE_BURN`, call `burnTransfer` |
| Burned, not minted | Collect A and B for `BURN_FINALIZED`, call `mintFromBurn`. Repeat until it succeeds |
| Locked after `refundAfter` | `refundDeposit` |
| Processing after `burnBefore` | `cancelProcessing`, then `cancelRegistration` at the destination |
| Minted to an order's address | `forward(order)`, then treat the new transfer like any other |
| An order's transfer was refunded | `release(order)` |

- **Signatures** go in ascending order of the signers' addresses, and there must be exactly as many as the quorum.
- **Where the XFN went:** `Forwarded` has the ID of the second transfer.
- **The relayer needs the order,** all of it. The chain only has its address until it is forwarded. The wallet gives it to the
  relayer and keeps a copy: whoever has the order can always finish the transfer.
- **Cardano:** the recipient in a transfer is a hash of the address, so the relayer needs the full address too.
- **Simulate each call first.** The error says what to do; see [13](#13-when-something-goes-wrong).
- **Send with more gas than the estimate.** `burnTransfer` and `mintFromBurn` write the block's time next to what is
  left of the chain's daily limit, and that write costs nothing when the time has not changed since the last one. An
  estimate made in that very second is about 2,800 gas short for the next block, and the transaction then runs out
  of gas. A quarter more than the estimate is plenty.

What the hub's side costs in gas, measured with two signatures from each group. Another signature costs about 6,000 more.
Each transaction has 21,000 and its data on top.

| Call | Gas |
| --- | --- |
| `lockForBridge` | 265,000 |
| `markProcessing` | 80,000 |
| `burnTransfer` | 105,000 |
| `registerTransfer` | 92,000 |
| `mintFromBurn` | 237,000 |
| `forward` | 440,000 |

A way across the hub needs `registerTransfer`, `mintFromBurn`, `forward`, `markProcessing` and `burnTransfer`: about
950,000 gas, and more than one million with the base cost of five transactions.

## 10. For wallets

To send from chain A to chain B across the hub:

1. Ask the hub whether the way is open: `getChain` for both chains, `getRoute` for both routes. Check that the amount is at most
   A's `supply` and `availableToday`, the token's `getMaxBridgeMintAmount`, and B's own limit for one mint.
2. Check that the recipient can receive on B: a trustline on Stellar, an opt-in on Algorand, `MPTokenAuthorize` on
   the XRP Ledger. On Solana the relayer can create the account.
3. Make a random 32-byte secret and its SHA-256, and a random salt.
4. Make the order. `owner` is the user's own address on the hub's chain.
5. Call `checkOrder`. Compute the address with
   [`forwardingAddress`](../../protocol/hub.mjs) and compare it with `addressOf` on the forwarder. **Stop if they differ.**
6. Store the order and the secret, encrypted, before sending anything.
7. Lock on chain A, with the order's address as the recipient.
8. Give the order to the relayer. Give it the secret when the deposit is processing.
9. Show the progress from the chains themselves: the first transfer, `Forwarded`, the second transfer.

**Deadlines.** With `F` for the finality of each end, these leave room for a slow relayer:

```text
refundAfter = now + 2·(F(source) + F(destination)) + 30 minutes
burnBefore  = refundAfter + F(source) + 1 hour
```

The order's windows are the same, for the second transfer. For Cardano this gives more than a day. Longer deadlines
cost the sender nothing if all goes well, but XFN that is stuck comes back later.

**Exchanges.** The protocol has no place for a memo, except the destination tag on the XRP Ledger. Do not send to an
exchange that needs one.

## 11. Choosing the hub's chain

XFN is live, at the same address, on Ethereum, Base, BNB Smart Chain, Avalanche and Robinhood Chain. Any of them can be the
hub. This decision is hard to change later, because every bridge is paired with the hub for good.

What matters, in this order: the chain must not stop or be rewritten; a block has to be final quickly, because that time
counts three times on every way across; and about a million gas for each way has to be affordable.

| Chain | Final after about | Gas | Depends on |
| --- | --- | --- | --- |
| Avalanche C-Chain | 2 seconds | Low | Its own validators |
| BNB Smart Chain | A few seconds | Low | A small set of validators |
| Ethereum | 15 minutes | High | The largest set of validators |
| Base | 15 to 20 minutes, on Ethereum | Very low | Ethereum, and one operator for the order of transactions |
| Robinhood Chain | As a rollup, on Ethereum | Very low | Ethereum, and one operator. A young network |

The times are approximate; measure them before deciding.

**Recommendation: Avalanche C-Chain.** Final blocks after seconds make a way across the hub take minutes, not an hour, it is
cheap, and no single operator can hold it up. Choose Ethereum instead if the strongest possible security matters more than
speed and price.

## 12. Putting it into operation

### 12.1 Deploy

```sh
cd token/evm
export HUB_SALT="XFN hub v1" XFN_ADMIN=0x... XFN_TOKEN=0x...
forge script script/DeployInterledgerHub.s.sol --sig 'predict()' --rpc-url "$RPC"     # shows the addresses
forge script script/DeployInterledgerHub.s.sol --rpc-url "$RPC" --account deployer    # simulates
forge script script/DeployInterledgerHub.s.sol --rpc-url "$RPC" --account deployer --broadcast --verify
```

Running it again deploys nothing twice. The addresses depend on the salt, the administrator and the token only, so the
other bridges can be prepared before the hub exists. The hub has no power until the token appoints it.

### 12.2 Order of the steps

| Day | On the hub's chain | On each other chain |
| --- | --- | --- |
| 0 | Deploy the hub and the forwarder. `setGuardian`. On the token: `proposeBridgeMinter(hub)` and `proposeChain` for each chain | Deploy the bridge. Propose the hub's chain, with type 1, and the bridge as minter |
| 2 | `activateBridgeMinter` and `activateChain`. Then `proposeRoute` for each chain | Activate both |
| 4 | `activateRoute` | Pair the bridge with the hub |
| 4 | Small transfers both ways, on every route | |

A route cannot be proposed before the token knows its chain, so this takes four days, not two.

### 12.3 Values to start with

| Setting | Start with | Why |
| --- | --- | --- |
| Validators | At least 3 of 5 in each group, by independent operators | One failure must not stop a route, and one theft must not matter |
| `dailyLimit` | At most 1% of the chain's supply, and no more than you could make good | An attacker can get it at once, and as much again over the next day |
| `addedSupply` | The other token's `totalSupply` | See [7.1](#71-opening-a-route) |
| The token's `getMaxBridgeMintAmount` | The highest daily limit, or less | Anything above could never arrive |
| Bridge fee | 0 | It applies on both mints of a way across |

**The live chains already have XFN.** The deployment records say that 100,000,000 XFN were created on each of the five. With
the hub on one of them, the other four each need that declared, minus anything burned since. Read the real numbers from
the chains. Consider starting each new chain with none: it then receives all its XFN from the hub, which counts every one.

### 12.4 A cautious start

1. Test networks first, with every chain that will be used, for some weeks.
2. An independent audit of the hub, the forwarder and each bridge.
3. On the main networks, one route with low limits.
4. More routes one at a time. The XRP Ledger last: its validators control the token's issuer directly, because that ledger
   runs no contracts, so it needs the lowest limit.

## 13. When something goes wrong

### 13.1 A call is refused

| Error | Meaning | What to do |
| --- | --- | --- |
| `UnknownRoute` | No route for this chain or bridge | Check the chain ID and the bridge |
| `RoutePaused` | The guardian stopped the route | Wait. Refunds work; burned XFN is minted once it is resumed |
| `RouteReplaced` | A registration on an old route | The transfer is refunded at its source. Send again to the new route |
| `SupplyExceeded` | More than the chain can have | At registration: the sender gets a refund. At a mint: **treat it as an attack** and pause the route, until you know that the declared supply was merely too low |
| `DailyLimitExceeded` | Too much from this chain today | At a mint: repeat when `availableToday` has grown. If the amount is above the whole limit, governance has to raise it. At registration: the amount is above the whole limit; send less |
| `InvalidCertificate` | Expired, another epoch, or not exactly the quorum | Collect new signatures |
| `InvalidSignature` | A signer is not in that group, or the order is wrong | Sort by address. Check that validators signed for this contract, chain and epoch |
| `InvalidTransfer` | A field does not match the route | Read the transfer from the source again |
| `InvalidState` | The step has happened already, or an earlier one has not | Read the state and continue from there |
| `InvalidDeadline` | Too late, or too early for a refund | Refund at the source |
| `InvalidPreimage` | Wrong secret, or no hashlock | |
| `InvalidAmount` | Nothing, less than the minimum, above the token's limit for one mint, or the hub is not the minter and paid a fee | |
| `InvalidReceipt` | The transaction, block hash or block number is empty | Read the receipt from the source again |
| `InvalidParty` | The recipient is not an account of that chain | Check the encoding |
| `InvalidConfiguration` | A setting is not allowed: a chain the token does not know, a bridge that had a route already, a validator in both groups, a quorum out of range, or too much XFN in total | Correct it, and propose again |
| `NotAdmin`, `NotAdminOrGuardian` | The caller has no such role | |
| `WrongChain` | The chain split and has another chain ID now. The hub works on the original chain only | |
| `NoProposal` | Never made, cancelled, replaced, or other arguments | Repeat the arguments from `Proposed` exactly |
| `ProposalNotReady`, `ProposalExpired` | Outside the seven days | Wait, or propose again |
| `BelowMinimum` | The order's XFN has not arrived, or less than expected did | Wait. If a fee made it smaller, the owner calls `release` |
| `AlreadyForwarded` | The order was used | `release`, or the owner forwards again |
| `OnlyOwner` | Somebody else released an order that was never forwarded | `forward` it, or the owner releases it |
| `NothingToRelease` | The order's address has no XFN | |
| `InvalidOrder` | A field is empty or not allowed | Call `checkOrder` before locking anything |
| The token's `BridgeMintingPaused`, `BridgeMintAmountTooHigh`, `MinimumRecipientAmountNotMet` | As in [`bridge.md`](bridge.md#75-mintfromburn-destination) | |

### 13.2 A transfer is stuck

| Where | What happens to the XFN |
| --- | --- |
| Locked, and nothing follows | Comes back to the sender after `refundAfter` |
| Processing, and no burn | Comes back to the sender after `burnBefore` |
| Burned, and no mint | Waits. It can be minted for ever, by anyone with the signatures |
| At an order's address | `forward`, or the owner calls `release` |
| At an order's address, and the order is lost | **Lost.** Nobody can compute the way in without all its fields. Wallets must store it before sending |
| At an order's address, and the owner's key is lost | It can still be forwarded once. If that comes back, it is lost |

### 13.3 An incident

**One chain or its validators are compromised.** You see a mint without a burn, `SupplyExceeded`, or a chain that split.

1. The guardian calls `pauseRoute` for that route. Every other route goes on.
2. Check what `getChain` says against the other chain's real supply. The difference is the damage.
3. The administrator proposes new validators, or a new bridge. The guardian looks out for proposals nobody expected.
4. If the other chain's XFN is worthless now, leave the route paused. The hub's own XFN is safe.

**The hub's administrator is compromised.** It can install nothing for two days, but it can replace the guardian and
resume routes as soon as its Timelock lets it. So act on both contracts:

1. The guardian cancels every proposal and pauses the routes, for as long as it still is the guardian.
2. The token's administrator removes the hub as minter with `clearBridgeMinter`, which acts at once. **This is the step that
   ends it.** After that the hub cannot mint, whoever controls it. Its administrator should therefore not be the token's.

**The hub has an error.** The token's pauser stops all bridge minting, and the token's administrator removes the hub.
Senders on the hub's chain get refunds from the hub, which need no role. XFN that was burned elsewhere and not minted has to
be settled by a new hub.

**The hub's chain stops.** Nothing moves between any chains until it runs again. XFN on each chain works as before. Transfers
towards the hub are refunded at their source after their deadlines.

**All relayers stop.** Nothing is lost. Anyone can run one, because everything it needs is public, except the orders.

## 14. Monitoring

Check all the time, from your own nodes:

| Check | Alarm if |
| --- | --- |
| For each chain: `getChain(chainId).supply` against the other token's `totalSupply` | The other chain has **more**. XFN was created there out of nothing |
| `totalSupply` of the hub's token + `remoteSupply` | It changes, except by `LimitsUpdated` with a declared supply, by `SupplyLowered`, or when a holder burns XFN |
| Each `TransferMinted` on the hub against a burn on the other chain | There is none |
| Each `TransferBurned` on the hub against a mint on the other chain | None after an hour or two |
| `availableToday` | Below 20% of the limit |
| `Proposed`, `AdminChanged`, `GuardianChanged`, `RoutePauseChanged`, `ValidatorsConfigured` | Always. Somebody has to know each one beforehand |
| The token's `BridgeMinterProposed` | Always |
| The hub's balance of XFN | Below `totalLocked` |

## 15. Trust and known limits

- **The validators are trusted.** The hub does not verify other chains by itself. If quorums of both groups of a route lie, they
  can mint up to the chain's supply, at the speed of the daily limit.
- **Group A and group B can together destroy a transfer.** If A attests a registration that does not exist and B permits the burn, the
  sender's XFN is burned and cannot be minted. They gain nothing by it.
- **Every route depends on the hub's chain.** That is the price of one contract instead of a pair for every two chains.
- **The declared supply is a statement by governance.** The hub cannot check it.
- **The administrator can, after two days, install validators of its own.** The delay, the guardian and the limits are what
  protects against that. They are worth little if the administrator is a single key.
- **A pause can hold back XFN that was burned elsewhere,** for as long as the administrator does not resume the route.
- **A chain's recipients can be unable to receive.** Then the second transfer comes back to the order's owner, on the hub's chain.
- **Not audited.** The tests below are the authors' own.
- **The validator and relayer programs do not exist yet.** Sections 8 and 9 are their specification.

## 16. Tests

```sh
forge test --match-path 'test/*Hub*'    # the hub, the forwarder and the deployment
./integration/run.sh                    # on real networks. Needs Docker; `run.sh direct` does not
```

| What is claimed | Test |
| --- | --- |
| Unmodified bridges work with the hub, both ways | `testSendsToEveryChainFromOneContract`, `testReceivesFromAChain` |
| Chains with 32-byte accounts and with destination tags work | `testServesChainsWithOtherAccounts` |
| Any chain reaches any other, with one secret | `testAChainReachesAnyOtherThroughTheHub`, and `integration/` |
| Routes are separate | `testValidatorsOfOneRouteAreNobodyOnAnother` |
| A chain cannot send back more than it has | `testAForgedTransferCannotExceedTheChainsSupply` |
| The daily limit works and cannot be used up by sending to and fro | `testTheDailyLimitSlowsWhatArrives`, `testSendingToAndFroUsesUpNoLimit` |
| A pause stops one route, and refunds go on | `testAPausedRouteStopsAloneAndStillRefunds` |
| Transfers survive a new bridge and new validators | `testReplacesAChainsBridge`, `testNewValidatorsVoidOldCertificatesButNoTransfer` |
| Proposals wait, expire, and end with their administrator | `testProposalsWaitExpireAndCanBeCancelled`, `testAHandoverLeavesThePreviousAdministratorNothing` |
| Nobody can redirect an order or keep its XFN | `testAnotherOrderIsAnotherAddress`, `testAReturnedTransferGoesToTheOwner` |
| No XFN appears or disappears, whatever the order of steps | `invariantSupplyIsConserved` |
| Governance can lower a chain's supply, and nothing is lost | `testLowersWhatAChainMaySendBack` |
| Hubs can be connected directly, both ways | `testEveryChainSendsToEveryOther`, and `integration/direct.mjs` |
| Traffic in a circle uses up credit, and governance can move it back | `testACircleUsesUpCreditUntilGovernanceMovesIt` |
| A chain that is taken over gets at most its credit on each connection | `testACompromisedChainTakesAtMostTheCreditOfEachRoute` |
| Transfers between hubs create neither XFN nor credit | `invariantCreditAndSupplyAreConserved` |

`integration/live.mjs` runs an Algorand node and two EVM nodes. It sends XFN from Algorand to the second EVM chain and back,
with the contracts and the deployment script that would be used. `integration/direct.mjs` runs two EVM nodes, whose hubs have the
same address. Every fact that is signed is read from the network where it happened.
