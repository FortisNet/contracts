# FortisNet Token

[All FortisNet contracts](../../README.md)

```text
src/ChainTypes.sol          Chain-type constants (EVM, RAW32, TAGGED20), each the layout of accounts
                            on a chain, and the 32-byte party encoding shared by the token's chain
                            registry and the bridge
src/FortisNetToken.sol      ERC-20, 6 decimals, 2bn local cap, permit, bridge-mint pause,
                            ERC-20 recovery, bridge-mint accounting, bridge-burn provenance, a
                            registry of counterpart chains, and optional 0-2% transfer and
                            bridge-mint fees routed to an administrator-configured treasury
src/XfnSale.sol             Fixed-price XFN sale for the native coin
src/HTLCEscrow.sol          Generic SHA-256 hashlock + timeout escrow for ETH and ERC-20 tokens
src/InterledgerBridge.sol   Version-1 burn-and-mint bridge with two independent validator groups;
                            always the EVM end of a route to another EVM chain or to a chain with
                            a different account model
src/InterledgerHub.sol      The same protocol with a route to every other chain, so that any two chains
                            can be connected. The chain's only bridge minter, in place of a bridge
src/HubForwarder.sol        Sends XFN that arrived on the hub's chain on to a third chain
test/                       Foundry unit tests for all modules
```

## Token behavior

- Name: `FortisNet Token`
- Symbol: `XFN`
- Decimals: `6`
- Maximum supply per deployment: `2_000_000_000 * 10**6`
- Supply is created once, at deployment. The constructor takes `(admin, initialSupply)` and mints
  `initialSupply` to `admin`, emitting `GenesisMint(admin, initialSupply)`. There is no `mint`
  function: after deployment no role, the administrator included, can create tokens except through
  the bridge. `initialSupply` may be zero (a chain whose supply arrives only through the bridge) and
  may not exceed `MAX_SUPPLY` (the deployment reverts with `CapExceeded`). Mint a non-zero genesis
  supply on exactly one chain; minting it on several multiplies the protocol-wide supply.
- `BRIDGE_MINTER_ROLE` is required for `mintForBridge`.
  Grant `BRIDGE_MINTER_ROLE` only to the approved bridge contract that verifies the validator
  multisignature threshold; never grant it directly to validator or operator EOAs.
- There is no global pause and no blacklist. Once minted, tokens can always be transferred, approved,
  and burned by their holders; no role can freeze an account or the token as a whole.
- `BRIDGE_MINTER_PAUSE_ROLE` can pause `mintForBridge` with `pauseBridge`, without affecting ordinary
  token activity. Only `DEFAULT_ADMIN_ROLE` can call `unpauseBridge`. The split is deliberate: an
  emergency stop is only worth as much as the speed it can be applied at, and a `TimelockController`
  holding `DEFAULT_ADMIN_ROLE` cannot act inside its own minimum delay. Resuming stays with the
  administrator, so a compromised pauser can stall bridge minting but cannot restart it.
- `burn` and allowance-authorized `burnFrom` are fee-free, require sufficient balance (and allowance
  for `burnFrom`), and reduce total supply.
- `burnForBridge(transferId, destinationChainId, amount)` is the outbound bridge path. It burns from
  the caller's own balance exactly as `burn` does and additionally emits
  `BridgeBurn(transferId, bridge, destinationChainId, amount)`, so a bridge burn is distinguishable
  from a holder burn in the token's own logs rather than only in the bridge's `TransferBurned`, and
  is attributed to a route. It is gated on `BRIDGE_MINTER_ROLE`: an open path would let anyone
  emit a fabricated transfer ID into reconciliation. That role has one holder, so the bridge-minter appointment
  governs both directions of a route, and `clearBridgeMinter()` stops outbound burns as well
  as inbound mints; a deposit already `Processing` on the bridge then cannot burn and becomes
  cancellable and refundable once its `burnBefore` passes. The destination chain must be registered
  in the chain registry, else the burn reverts with `ChainNotRegistered(destinationChainId)`. That
  is defence in depth against a bridge paired with a chain governance never approved, and in a
  correctly paired deployment it is unreachable because `setCounterpart` requires the registration
  first. The refusal is deliberate: a burn toward a chain that could never mint would be the point
  of no return for a transfer with nowhere to go, whereas a refused burn leaves the deposit
  `Processing` on the bridge and refundable through `cancelProcessing` once `burnBefore` passes.
  `pauseBridge` does not stop `burnForBridge`, because that pause exists to halt issuance and the
  bridge could destroy its escrow with plain `burn` regardless.
  The token stores nothing per burn and does not deduplicate transfer IDs on this path: a repeated
  ID in `BridgeBurn` is a bridge defect for reconciliation to flag.
- `maxBridgeMintAmount` is the largest gross amount one `mintForBridge` call may carry. It defaults to
  1,000,000 XFN and cannot exceed `MAX_SUPPLY`. `DEFAULT_ADMIN_ROLE` lowers it instantly with
  `setMaxBridgeMintAmount` (which refuses any increase with `BridgeMintLimitIncreaseRequiresProposal`)
  and raises it only through `proposeMaxBridgeMintAmount` and, after the 2-day `CONFIG_DELAY`,
  `activateMaxBridgeMintAmount`. It bounds the damage of a single malformed mint; it does not bound what a compromised
  bridge can issue, because the limit is per transaction with no cumulative accounting and a holder of
  `BRIDGE_MINTER_ROLE` can split a mint across calls. `pauseBridge` is the control for that case.
  Lowering the limit strands any transfer already burned above the new value, and raising it to
  release one stuck transfer raises it for every transfer, so treat a decrease as an operation that
  waits for outstanding burns to settle. Increases are safe to apply immediately. The constructor
  emits `MaxBridgeMintAmountUpdated(0, 1_000_000 XFN)` so the genesis limit is visible in logs.
- `RECOVERY_ROLE` together with `FEE_EXEMPT_ROLE` can recover accidental ERC-20 transfers sent to
  the token contract. The initial administrator receives both roles; separately appointed recovery
  operators must be granted both roles. The treasury and the bridge minter can never hold
  `RECOVERY_ROLE`: `setTreasury` and `activateBridgeMinter` give their appointee `FEE_EXEMPT_ROLE`, which
  is half of that gate, so `grantRole` refuses `RECOVERY_ROLE` for either office holder and both
  setters refuse a candidate that already holds it (including the administrator). They revert with
  `TreasuryCannotHoldRecoveryRole` and `BridgeMinterCannotHoldRecoveryRole`. Recovery refuses
  the token contract itself as recipient, which would move nothing while still emitting
  `RecoveredERC20`.
- `transferFeeBps` defaults to `0` and applies to ordinary transfers. `bridgeFeeBps` also defaults
  to `0` and applies only to `mintForBridge`. `DEFAULT_ADMIN_ROLE` can configure either fee from
  `0` to `200` basis points (0% to 2%) using `setTransferFee` and `setBridgeFee`. The 2% maximum
  is hardcoded in the token and cannot be increased; both fees use
  the treasury configured by `setTreasury`.
  `BridgeFeeUpdated` and `TransferFeeUpdated` report both the previous and new basis-point rates as
  indexed `uint16` values. `TransferFeeCollected` reports the token fee amount as `uint128`;
  event consumers must use these updated signatures.
- Transfer fees apply to non-mint/non-burn transfers unless the sender or recipient has
  `FEE_EXEMPT_ROLE`; minting and burning are not charged.
- The live treasury always holds `FEE_EXEMPT_ROLE` and cannot lose it: `revokeRole` and
  `renounceRole` refuse the removal with `TreasuryMustStayFeeExempt`, and only `setTreasury` moves
  the role when the treasury is replaced. Without this, a treasury that lost the role would receive
  gross amounts that `quoteTransfer` and `BridgeMintRecord.recipientAmount` report as net.
- The appointed bridge minter holds `FEE_EXEMPT_ROLE` in the same way: `activateBridgeMinter` grants it on
  appointment and releases it on replacement, and `revokeRole` and `renounceRole` refuse the removal
  with `BridgeMinterMustStayFeeExempt`. The release is unconditional, so an account that needs the
  exemption for another purpose must not be appointed minter; an account that is both treasury and
  minter keeps it until it has left both offices. The bridge is a transfer party on the lock and
  refund legs of every outbound transfer. Without the exemption a 2% transfer fee would be taken on
  lock, again on refund, and the destination bridge fee would come on top, so a user could lose close
  to 4% on a round trip. With it, the bridge fee is the single charge for bridging.
- Bridge minting honours `FEE_EXEMPT_ROLE` on the destination recipient exactly as ordinary
  transfers do, so an exempt recipient receives the full gross amount.
- Bridge minting uses `bridgeFeeBps`: when enabled, the gross bridge amount is split between the
  destination recipient and the treasury. The two allocations still sum to the exact source-side
  burned amount, preserving bridge accounting.
- Each bridge-mint transaction has an administrator-configured maximum gross amount. It defaults to
  `1,000,000 XFN`, cannot exceed the local supply cap, and is measured before any bridge fee. The
  limit is an additional per-transaction control; the local total-supply cap still applies.
- `mintForBridge` binds each mint to the source chain ID, Interledger `transferId`, minimum
  recipient amount, source burn reference, and source burn index. It records the source burn,
  gross amount, recipient, and net recipient amount, rejects a repeated transfer ID, and rejects
  reuse of the same source burn under another transfer ID. The source chain must be registered in
  the chain registry, else it reverts with `ChainNotRegistered(sourceChainId)`; because
  `proposeChain` refuses the zero ID and the local chain ID, that one check also rules out a mint
  "from" this chain, which under burn-and-mint is never a source. Whether the route is open is not
  decided here: that is the bridge's and its validators' business. `InvalidBridgeMintEvidence` is
  reserved for a zero `transferId` or a zero `sourceBurnReference`.
  The two evidence parameters follow one rule on every chain, whatever its registered type:
  `sourceBurnReference` is the burn transaction's identifier when that identifier is 32 bytes, and
  its `sha256` digest when it is longer; `sourceBurnIndex` is the position of the burn inside that
  transaction under the chain's own ordering, and `0` on a chain whose transactions carry exactly
  one burn. On an EVM chain that is the transaction hash and the block-relative JSON-RPC `logIndex`
  of the source bridge's `TransferBurned` event (not its array position within a transaction
  receipt). The token cannot inspect the source chain, so it relies on the bridge and its
  validators to apply that derivation.
  Both `mintForBridge` and `computeSourceBurnId` accept `uint64 sourceChainId`,
  `bytes32 sourceBurnReference` and `uint32 sourceBurnIndex`. `mintForBridge` accepts
  `uint128 grossAmount` and `uint128 minimumRecipientAmount`, and returns `uint128 recipientAmount`
  and `uint128 feeAmount`. Its parameter order is `(transferId, sourceChainId, sourceBurnReference,
  sourceBurnIndex, recipient, grossAmount, minimumRecipientAmount)`, grouping the source-burn
  evidence together. The recipient is always an EVM `address`: the token only ever mints on its own
  chain. The bridge's `IBridgeToken` interface uses the same signature and safely converts its
  `uint256` transfer amounts, chain ID and receipt index before calling the token.
- The token's `BridgeMint` event is
  `BridgeMint(bytes32 indexed transferId, uint64 indexed sourceChainId, bytes32 sourceBurnReference,
  uint32 sourceBurnIndex, address indexed recipient, uint128 grossAmount, uint128 recipientAmount)`.
  Derive the fee as `grossAmount - recipientAmount`. The indexed set is the transfer ID, the source
  chain and the recipient; the burn reference is not indexed. To find the mint for a known source
  burn, compute `computeSourceBurnId(sourceChainId, sourceBurnReference, sourceBurnIndex)`, read the
  transfer ID from `bridgeMintTransferIdsBySourceBurn`, and filter `BridgeMint` by that ID. Indexers
  must use the updated ABI.
- When a bridge-mint fee is actually taken the token also emits
  `BridgeFeeCollected(transferId, recipient, treasury, grossAmount, feeAmount)`. The treasury leg of
  a bridge mint is itself a mint, so it never produces `TransferFeeCollected`; an indexer that sums
  only that event undercounts fee revenue by every bridge fee. Sum both events for total revenue, or
  read `BridgeFeeCollected` for bridge revenue and `TransferFeeCollected` for transfer revenue. No
  `BridgeFeeCollected` is emitted when the fee rounds down to zero, the recipient holds
  `FEE_EXEMPT_ROLE`, or the bridge fee is disabled.
- `getBridgeMintRecords(bytes32)` returns a `BridgeMintRecord` struct:
  `(uint64 sourceChainId, uint32 sourceBurnIndex, address recipient,
  bytes32 sourceBurnReference, uint128 grossAmount, uint128 recipientAmount)`.
  Calculate the fee as `record.grossAmount - record.recipientAmount`; it is not stored separately.
  Unknown IDs return a zero-filled record. Solidity has no `null` value; check
  `record.sourceBurnReference == bytes32(0)` to identify an absent record.
  Storage packs the chain ID (`uint64`), burn index (`uint32`), and recipient into one slot.
  The token's ABI decoder rejects chain IDs above `2**64 - 1`, burn indexes above `2**32 - 1`,
  and amount inputs above `2**128 - 1`. The configured mint limit and supply cap
  still apply. Bridge-mint amounts are calculated as `uint128` and assigned directly to storage.
  The bridge checks the conversion from its `uint256` receipt index before calling the token.
  Rejected evidence does not mint or record a transfer. Clients must use the updated ABI for the
  struct result; its field order and types differ from the earlier getter's separate return values.
- Collected fees are transferred immediately during the token transfer; there is no pending fee
  balance that requires a later withdrawal transaction.
- Fees are collected in the configured treasury account for subsequent governance-approved use,
  such as distribution to the XFN network or burning. The token contract routes the fee to the
  treasury but does not itself decide whether the treasury later distributes or burns those tokens.
- `FEE_EXEMPT_ROLE` can be granted to other trusted escrow contracts, such as `HTLCEscrow`, when
  exact internal settlement amounts are required; the appointed bridge minter receives it
  automatically. Without the exemption, escrow transfers are subject to the configured fee and should
  be accounted for using the net amount received.
- `ERC20Permit` is included for signature-based approvals.
- The genesis mint emits `GenesisMint(recipient, amount)` in addition to the ERC-20 `Transfer` from
  the zero address, so it is distinguishable from bridge minting in logs without correlating a
  `BridgeMint`. A zero `initialSupply` emits neither.

### Chain registry

The token keeps its own allowlist of counterpart chains, independent of the bridge minter. A chain
must be registered before it can be the source of a `mintForBridge` or the destination of a
`burnForBridge`, and the bridge reads the registry once, at `setCounterpart`, to learn its
counterpart's type. A registration records facts about a chain, its identifier and the layout of
its accounts, and nothing about policy: whether a route is open, paused or closed is decided by the
bridge that operates it and by its validators, never by the token, so a registration is permanent
and there is no way to disable one.

- Registration takes two steps and a fixed 2-day wait (`CONFIG_DELAY`, which the administrator
  cannot shorten). `proposeChain(uint64 chainId, uint8 chainType)`, held by `DEFAULT_ADMIN_ROLE`,
  emits `ChainProposed(chainId, chainType, readyAt)`; after `readyAt` anyone may call
  `activateChain(chainId)`, which registers it and emits `ChainRegistered`. Until then the
  administrator or the emergency pauser can withdraw it with `cancelChainProposal(chainId)`, and
  `getPendingChain(chainId)` reports it with its activation window. Because anyone may activate it
  once ready and a registration is permanent, cancel a mistaken proposal before it becomes ready. `proposeChain` reverts with `InvalidChainId` for the zero
  ID or the local `block.chainid` (under burn-and-mint a chain is never its own counterpart),
  `InvalidChainType` for an unknown type, `ChainAlreadyRegistered` for an ID that is already
  registered, and `ChainAlreadyProposed` while a proposal for it is pending; `activateChain` reverts
  with `NoPendingChain`, `ProposalNotReady(readyAt)` or `ProposalExpired(expiresAt)`. The type is immutable once set: it is the layout of
  accounts on that chain, against which the bridge validates every party it commits to in a
  transfer with that chain, so changing it would re-interpret every party already committed under
  that ID. A mistyped registration cannot be fixed or removed: register the correct chain under a
  fresh ID and never pair a bridge with the wrong one.
- `getChainType(uint64 chainId)` returns the registered `uint8` chain type, `0` when the chain is
  not registered.
- `mintForBridge` reverts with `ChainNotRegistered(sourceChainId)` for an unregistered source and
  `burnForBridge` with `ChainNotRegistered(destinationChainId)` for an unregistered destination.
  Both are defence in depth against a bridge paired with a chain governance never approved; in a
  correctly paired deployment they are unreachable, because `setCounterpart` requires the chain to
  be registered first.
- The only registry event is `ChainRegistered(uint64 indexed chainId, uint8 chainType)`.
- Chain identifiers are `uint64`: the EIP-155 ID for an EVM chain, and a governance-assigned value
  for a chain that has none. Keep such values above `2**32`, where no production EVM chain lives, so
  they can never collide with an EVM chain ID this token could later pair with. The registry cannot
  check that convention, only that the value is neither zero nor this chain.
- Chain types are the constants of the `ChainTypes` library: `EVM = 1`, `RAW32 = 2`, `TAGGED20 = 3`;
  `0` means unregistered. A type describes the layout of accounts on a chain, not a named chain:

  | Chain type | Accounts on the chain |
  |---|---|
  | `EVM` | 20-byte addresses, as on this chain |
  | `RAW32` | opaque 32-byte identifiers, such as a 32-byte public key |
  | `TAGGED20` | 20-byte identifiers that may carry a 32-bit destination tag |

  A chain is registered under the type whose layout its accounts fit, so supporting a new chain is
  a registry entry, not a code change. The type does not affect how a source burn is referenced in
  `mintForBridge`; one rule covers every chain:

  | Field | Rule | On an EVM chain |
  |---|---|---|
  | `sourceBurnReference` | the burn transaction's identifier when it is 32 bytes, else its `sha256` digest | the transaction hash |
  | `sourceBurnIndex` | the burn's position inside that transaction under the chain's own ordering; `0` where a transaction carries exactly one burn | the block-relative JSON-RPC `logIndex` of the burn event |

  Solidity has no `bytes64`, so a longer transaction identifier is referenced by a 32-byte digest
  that anyone can recompute; the raw identifier is not stored on chain.
- There is no per-route amount cap: `MAX_SUPPLY` is `2e15` base units, which already fits in a
  64-bit integer, the narrowest amount type a counterpart's token standard is expected to use.

### Party encoding

The bridge names every party of a transfer (both bridges, both tokens, the depositor and the
recipient) as a `bytes32` encoded per the chain type of the chain the party lives on. The rule is
fixed in `ChainTypes` and every participant (the contracts, the oracle, the counterpart chain's
bridge implementation, indexers) must apply the same one:

| Chain type | Encoding of a party in `bytes32` |
|---|---|
| EVM | 12 zero bytes, then the 20-byte address (the `uint160` value) |
| RAW32 | an opaque 32-byte account identifier, used as is; any non-zero value |
| TAGGED20 | byte 0 flags (`0` = no tag, `1` = destination tag present), bytes 1-4 the destination tag as a big-endian `uint32` (zero when absent), bytes 5-11 zero, bytes 12-31 the 20-byte account identifier |

The 20-byte account of both EVM and TAGGED20 parties occupies the same low 160 bits. A zero party
is never valid on any chain, an EVM party with any of its upper 12 bytes set is malformed, and a
TAGGED20 party is malformed when the account identifier is zero, the flags byte is not `0` or `1`,
the reserved bytes are non-zero, or a tag is present without the flag. Where one account both
issues the token and operates the bridge, the two parties may be equal.

### Integrating with the transfer fee

When `transferFeeBps` is non-zero the token is **fee inclusive**: the fee is taken out of the
transferred amount, not added on top. `transfer(to, value)` therefore credits `to` with
`value - fee`, and emits **two** `Transfer` events, one to the treasury and one to the recipient.
`transferFrom` consumes the full `value` from the allowance while delivering `value - fee`, so an
integration that approves exactly what it intends to deliver will come up short by the fee.

Call `quoteTransfer(from, to, value)` to get `(netToRecipient, feeToTreasury)` for the current
configuration rather than reimplementing the rule, which also depends on `FEE_EXEMPT_ROLE` on either
party; the treasury always holds it. It is a quote for the current block: a later
`setTransferFee` or treasury change alters it, and it deliberately ignores balance and allowance,
both of which are enforced when the transfer actually runs. Exchanges and
routers should credit the amount actually received rather than the amount requested.

FortisNet is a cross-chain token. The 2 billion figure is a protocol-wide target, not a value
that one EVM token contract can independently enforce. An inbound bridge transfer increases the
destination chain's local `totalSupply`; an outbound transfer burns tokens and decreases the source
chain's local `totalSupply`. Local supplies can therefore differ and change over time. The bridge,
its validator policy, and issuance governance must reconcile burns and mints across all supported
chains to preserve the global supply invariant.

The default administrator uses OpenZeppelin `AccessControlDefaultAdminRules` with an initial two-day
administrator-transfer delay. The administrator can schedule increases or reductions, including to
zero, using `changeDefaultAdminDelay`, or cancel a pending change with `rollbackDefaultAdminDelay`.
The `ADMIN_DELAY` constant initializes this value; it does not prevent runtime changes. This is a
handover delay, not a delay on ordinary administrator operations. In production, use the following
governance topology:

- `DEFAULT_ADMIN_ROLE`: a `TimelockController` controlled by a Safe. **Not a bare Safe.** As above,
  the administrator-transfer delay covers handover only, and the token's own 2-day `CONFIG_DELAY`
  covers only appointing a bridge minter, registering a chain and raising `maxBridgeMintAmount`:
  `setTransferFee`, `setBridgeFee`, `setTreasury` and lowering the limit execute in the block the
  administrator sends them. The Timelock is the only thing that puts a
  delay in front of those, so treat it as required rather than as one of two options. The
  administrator also receives the genesis supply, so distributing it is itself a Timelock operation.
- `BRIDGE_MINTER_ROLE`: the deployed `InterledgerBridge` contract, which verifies the validator
  multisignature threshold. Do not grant it directly to validator EOAs, the Timelock, or the Safe. The token stores
  exactly one bridge-minter address. Appointment takes two steps and a fixed 2-day wait
  (`CONFIG_DELAY`, which the administrator cannot shorten): `proposeBridgeMinter(candidate)` emits
  `BridgeMinterProposed(candidate, readyAt)`, and after `readyAt` anyone may call
  `activateBridgeMinter()`. The delay gives holders and monitors a fixed window to see a new minting
  authority coming and react before it can mint. The administrator or the emergency pauser can
  withdraw a proposal with `cancelBridgeMinterProposal()`, and the administrator can remove the
  current minter with `clearBridgeMinter()`, which also cancels any pending proposal. These carry no
  delay of their own, but under a Timelock-held administrator the administrator's calls still wait
  the Timelock's delay -- which is why the emergency pauser may cancel too. A new proposal replaces a pending one
  and restarts its clock. The candidate need not be deployed when proposed, so a bridge's
  predicted CREATE2 address can be proposed alongside its chain; activation rejects EOAs and
  EIP-7702 delegated EOAs. Both steps reject the token itself, the current and pending default
  administrator, and a holder of `RECOVERY_ROLE`, while `beginDefaultAdminTransfer`
  refuses the bridge minter in turn, so the separation holds in either order. Activation also grants
  the appointee `FEE_EXEMPT_ROLE` and releases it from the minter it replaces. These checks do not
  authenticate the bridge implementation, and the administrator check catches only the administrator
  itself -- a Safe that merely controls it looks like any other contract here -- so deployment review
  must verify deployed bytecode (and any proxy implementation/control), token and chain bindings,
  counterpart addresses, independent validator groups, and quorums before assigning mint authority.
- `BRIDGE_MINTER_PAUSE_ROLE`: a separate emergency Safe, so bridge minting can be paused without
  waiting for the administrative timelock. Hold it somewhere that can execute in one transaction;
  leaving it on a Timelock defeats its purpose. Resuming bridge minting requires the default
  administrator and therefore a scheduled Timelock operation when the Timelock holds that role.
  The role is bootstrapped on the deploying administrator so the token is never without a pauser;
  as the first governance operation after deployment, grant it to the emergency Safe and revoke it
  from the administrator.

Administrator handover moves `DEFAULT_ADMIN_ROLE` and strips the outgoing administrator's operational
roles in the same acceptance transaction: `BRIDGE_MINTER_PAUSE_ROLE`, `RECOVERY_ROLE`, and
`FEE_EXEMPT_ROLE` unless the outgoing administrator is the live treasury. Each strip is an ordinary `RoleRevoked`, so monitors see the clean-up without a new event
type. Nothing is copied to the incoming administrator, which must grant the operational roles to its
operators explicitly. `BRIDGE_MINTER_ROLE` is never involved: scheduling refuses the bridge minter as
successor and both bridge-minter steps refuse the current and pending administrator, so the two roles can
never meet.

The stripping runs in the acceptance, which only the incoming administrator sends, so a lost outgoing
key can never block a scheduled handover. An earlier design checked for stale roles in the revoke hook
and was removed for exactly that reason: it would have made a handover impossible to complete if the
outgoing key were lost after scheduling, which nobody could then repair.

### Delayed configuration: what it covers and what it does not

Every step that grants issuance authority waits a fixed 2-day `CONFIG_DELAY` that no role can
shorten, then must be activated within `PROPOSAL_WINDOW` (7 days) or expire:

| Contract | Propose (administrator) | Activate (anyone, after 2 days) | Cancel |
| --- | --- | --- | --- |
| token | `proposeBridgeMinter` | `activateBridgeMinter` | administrator or `BRIDGE_MINTER_PAUSE_ROLE` |
| token | `proposeChain` | `activateChain` | administrator or `BRIDGE_MINTER_PAUSE_ROLE` |
| token | `proposeMaxBridgeMintAmount` (raise only) | `activateMaxBridgeMintAmount` | administrator or `BRIDGE_MINTER_PAUSE_ROLE` |
| bridge | `proposeValidators` | `activateValidators` | administrator or the bridge's `GUARDIAN_ROLE` |

Pending proposals belong to the administrator that made them: accepting an administrator handover or
renouncing the role voids every pending proposal on that contract (`ProposalsInvalidated`), so a
successor starts clean and nothing is left for anyone to activate after a renounce.

Be precise about what this buys. **The delay is a warning window, not a veto by itself.** An
administrator that controls both the token and the bridge can still rotate the validators to its own
keys and raise the limit, and two days later mint unbacked supply, if nobody acts in between. What
the window enables is: holders and integrators see `ValidatorsProposed`, `BridgeMinterProposed`,
`ChainProposed` or `MaxBridgeMintAmountProposed` and react; and the guardian / emergency pauser,
which acts in one transaction, cancels the proposal or pauses bridge minting. Those protections only
work if the guardian roles are held by a separate emergency Safe and those four events are monitored
with alerting. Both roles start on the administrator; `deploy/deploy-bridge.js` hands them to the
Safe named by `EMERGENCY_SAFE` (and warns while they are still on the administrator). Raising fees
(capped at 2%) and changing the treasury remain undelayed.

Two operating rules follow from what the contracts cannot check:

- **Cancel any minter proposal whose candidate has no reviewed code by `readyAt`.** A candidate may
  legitimately be a not-yet-deployed CREATE2 address, but code can appear in the same block as
  activation, so the review must happen during the window, not after it.
- **Lowering the per-mint limit cancels a pending raise** (`setMaxBridgeMintAmount` does it), so an
  emergency reduction cannot be undone by an older proposal two days later.

Three situations are not covered by the contract and remain governance rules:

- Renouncing `DEFAULT_ADMIN_ROLE` to nobody has no acceptance and strips nothing. A token with no
  administrator can never resume bridge minting, so never renounce while any
  `BRIDGE_MINTER_PAUSE_ROLE` holder exists.
- Recovering from a compromised bridge pauser must batch `revokeRole(BRIDGE_MINTER_PAUSE_ROLE, ...)`
  and `unpauseBridge` in one Timelock `executeBatch`. Unpausing alone lets the pauser re-pause in the
  next block, and every cycle costs the protocol another full delay.
- A bridge or validator compromise can be contained with `pauseBridge` or `clearBridgeMinter()`,
  but tokens already minted without backing cannot be frozen or clawed back, because the token has no
  pause and no blacklist. Incident response for unbacked supply is off-chain (exchange coordination,
  reconciliation, and governance-approved supply correction), so monitor `BridgeMint` against source
  burns continuously rather than relying on an after-the-fact freeze.

When using a `TimelockController`, grant its proposer and canceller roles to the Safe, configure the
required minimum delay, and use a controlled executor or an open executor that can only execute already
scheduled operations. The Timelock should be self-administered after setup. The token constructor accepts
the governance contract as `admin`; it does not attempt to identify whether that contract is a Safe or a
Timelock, so deployment configuration and operational review remain required. A Timelock controlling
`DEFAULT_ADMIN_ROLE` should be the Timelock when delayed governance is required. The token does not
duplicate Timelock queues for bridge-minter or fee changes.

The genesis mint and `mintForBridge` draw on the same local `MAX_SUPPLY`. A chain that minted the
full 2bn at genesis has no headroom until tokens bridge out, which is the intended shape: inbound
mints there can only return supply that previously left. Because issuance after deployment is
bridge-only, local supply can never exceed what genesis created plus what the bridge settled.

The fee administrator should configure the treasury before enabling a non-zero fee. The treasury may
be an externally owned account or, preferably, a multisig.

## Version-1 bridge flow

`InterledgerBridge` uses **burn-and-mint in both directions**. Every party of a transfer (both
bridges, both tokens, the depositor and the recipient) is a `bytes32` encoded per the chain type of
the chain it lives on, so one transfer format and one transfer ID describe a route to another EVM
chain or to a chain with a different account model. The EIP-712 domain version is `"1"` and the
transfer ID is `keccak256(abi.encode(BRIDGE_TRANSFER_V1, transfer))` with
`BRIDGE_TRANSFER_V1 = keccak256("FNX_BRIDGE_TRANSFER_V1")`. This is the first version of the
protocol; nothing is deployed against an earlier one. The generic `HTLCEscrow` remains separate.

This contract is always the EVM end of a route: it mints to and refunds EVM accounts only, and it
validates the remote parties against the chain type the local token has registered for the
counterpart. The other end of a non-EVM route is outside this repository; the deployment notes
below say what such a counterpart must provide.

1. Alice calls `lockForBridge` on A. The transfer commits to both chains, bridges and tokens,
   the depositor, recipient, actual amount received, minimum destination amount, nonce, hashlock
   and deadlines. The recipient is a party on the counterpart chain, encoded per its chain type;
   for an EVM counterpart pass Alice's address left-padded to 32 bytes for same-address bridging,
   and a smart wallet may need an explicit alternative. The lock is refused with `InvalidParty`
   when the recipient is malformed for the counterpart chain type or names the destination bridge
   or token, because a mint to either would be impossible and the burn permanent. The bridge does
   not consult the token's chain registry here: it stored the counterpart's type at pairing, and
   whether the route is open is the bridge's and its validators' business, not the token's.
2. Group A verifies the finalized source lock and signs `LOCK_FINALIZED`. A relayer submits
   `registerTransfer` on B, creating an `AwaitingBurn` registry keyed by the shared transfer ID.
   B refuses a recipient that is not a well-formed EVM party, or that is B's bridge or token, and a
   depositor malformed for its counterpart's chain type, with `InvalidTransfer`.
3. Group A verifies that registry transaction is finalized on B and signs `REGISTRY_FINALIZED`
   for A. `markProcessing` binds the source escrow to the registry receipt and disables ordinary refund.
4. Group B independently checks both finalized states. Its `AUTHORIZE_BURN` certificate and the
   preimage allow `burnTransfer` on A. Burning the escrow and entering `Burned` happen atomically.
   The bridge burns through the token's `burnForBridge(id, counterpartChainId, amount)`, which
   emits `BridgeBurn` keyed by the transfer ID and destination chain, so it must hold
   `BRIDGE_MINTER_ROLE` on its local token for outbound transfers too. The token refuses the burn
   with `ChainNotRegistered` for a destination it does not know, which a correctly paired
   deployment never hits; a refused burn leaves the deposit `Processing` and refundable.
5. **Both groups independently verify the finalized burn** and sign `BURN_FINALIZED` for B.
   `mintFromBurn` atomically mints to the committed recipient, decoded to its EVM address, and marks
   the registry `Minted`. B's token refuses the mint with `ChainNotRegistered` for a source it does
   not know, again unreachable when correctly paired; any token revert unwinds the bridge's state,
   and the mint is retried once its cause is resolved.
   Lock, registration, burn authorization, and supply certificates cannot authorize minting.

Any account may relay valid certificates; relayers never take ownership of escrow or choose the
mint recipient. Group membership is enforced by the bridge, with disjoint addresses, separate
quorums, sorted distinct signatures, and an epoch that invalidates old certificates on rotation.
Separate addresses alone do not establish operational independence.

### Recovery

- `Locked`: anyone may call `refundDeposit` after `refundAfter`; funds go to the depositor.
- `Processing`: ordinary refund is disabled. If no burn occurs, anyone may call `cancelProcessing`
  at or after `burnBefore`. Burning is only allowed strictly before that deadline, so a cancelled
  transfer cannot subsequently burn.
- `Burned`: source refund is permanently unavailable. Retry destination minting, renewing
  expired certificates or certificates invalidated by validator rotation, without changing the ID.
- Tokens sent to a bridge by a plain transfer are not escrow. The bridge administrator can return
  the amount above `totalLocked` with `recoverExcess`; the escrow itself is unreachable from it.
- Destination registries have no automatic expiry. `cancelRegistration` requires both groups to
  attest a finalized source refund/cancellation. It cannot cancel an already minted registry.
- The token has no per-route stop: route policy belongs to the bridge that operates the route and
  to its validators, without whose attestations nothing moves. The token-level stops are
  `pauseBridge` (all inbound mints) and `clearBridgeMinter()` (all mints and burns); there is no
  global pause.

Thirty minutes is an example refund window, not a chain-independent finality recommendation.
The depositor selects both deadlines; oracle operators must decline unsafe windows before processing.
A bridge-mint pause, missing mint authority, or destination cap exhaustion can delay
completion. A reverted token call rolls back bridge state, allowing a later retry once its
cause is resolved.

## Supply accounting

Assuming honest required quorums, correct tokens, and no external issuance/burns:

```text
sum(totalSupply on supported chains) + finalized burns awaiting mint = initial global supply
```

Escrowed tokens are already included in source `totalSupply`; do not add them again. Burning reduces
source supply before destination mint restores it. Destination recipient and treasury allocations
sum to the exact burned amount. The appointed bridge minter is fee-exempt, so with the bridge
appointed on its local token the lock, refund and burn legs are fee-free and the destination bridge
fee is the only charge. A bridge that is not the appointed minter pays the transfer fee on lock and
on refund like any holder; it commits to the amount it actually received, and `minimumReceived` lets
the depositor bound that. Destination bridge-mint fees use `bridgeFeeBps` and follow the token's
recipient exemption rules.

Every local supply change is attributable from the token's logs alone: `GenesisMint` for the
one-time deployment issuance, `BridgeMint` and `BridgeFeeCollected` for inbound bridge settlement,
`BridgeBurn` for outbound bridge burns, and any remaining `Transfer` to the zero address is a holder
burn. Both bridge events carry the counterpart chain ID (`BridgeBurn` its destination, `BridgeMint`
its source), so a per-route reconciliation needs no bridge logs. The bridge's `TransferBurned` and
`TransferMinted` stay the richer records, with receipts and supply snapshots, and the two sets
should agree one-to-one by transfer ID.

`totalLocked`, `totalBurned`, `totalMinted`, and `totalRefunded` track each bridge's local operations.
The burn receipt includes its event-time source supply snapshot. Separately, `reportRemoteSupply`
stores monotonically newer, dual-attested finalized end-of-block supply checkpoints for the paired
chain. These snapshots can lag; they never authorize minting or prove a global supply cap.

Each instance supports **one immutable counterpart**. A multi-chain deployment needs one pair per
route or a separately designed route registry, plus external reconciliation of all routes. Identical
instantaneous supply statistics across independent chains are not provided. The token's `MAX_SUPPLY`
is a local cap, and existing token administrators/minters can issue outside the bridge. A non-EVM
counterpart keeps its own supply in its own amount type; `MAX_SUPPLY` (`2e15` base units) fits a
64-bit integer without a per-route cap, and the reconciliation above sums those supplies like any
other.

## Deployment and operator requirements

1. Deploy the home-chain token with the full intended `initialSupply`, which is minted to the
   administrator in the constructor, and every other chain's token with `initialSupply = 0`. There
   is no later mint, so the genesis amount is final. This reference is for these token semantics,
   not arbitrary rebasing/burnable tokens.
2. Propose the counterpart chain on each token with `proposeChain(counterpartChainId, chainType)` and,
   at least 2 days later, register it with `activateChain(counterpartChainId)`. Propose the bridge
   minter (step 5) at the same time so both delays run together. Use
   the EIP-155 ID and `ChainTypes.EVM` for an EVM counterpart, or the governance-assigned ID
   (above `2**32`) and whichever of `ChainTypes.RAW32` or `ChainTypes.TAGGED20` the counterpart's
   accounts fit otherwise. This must precede pairing:
   `setCounterpart` reads the counterpart's type from this registry, and an unregistered chain has
   no type, so no party can be valid for it.
3. Deploy a bridge on each chain with the remote chain ID and a `ValidatorConfig` containing two
   disjoint groups and their quorums. Use independently operated threshold groups in production.
   Both chain IDs must fit in 64 bits, which every production chain does; the constructor refuses
   otherwise because the token receives the source chain ID as `uint64`.
4. Call `setCounterpart(remoteBridge, remoteToken)` on each bridge exactly once, passing both
   parties as `bytes32` encoded per the counterpart's chain type (an EVM address left-padded with
   12 zero bytes; see the party encoding table), and verifying both chain, bridge and token
   bindings. It reverts with `InvalidConfiguration` when the counterpart chain is not registered on
   the local token or either party is malformed for its type, stores the chain type as
   `counterpartChainType`, and emits `CounterpartConfigured(bridge, token, chainType)`. Where one
   account both issues the token and operates the bridge, the two parties may be equal.
5. Assign each reviewed bridge with `proposeBridgeMinter` on its local token (its predicted address
   can be proposed before it is deployed) and, once deployed and at least 2 days later,
   `activateBridgeMinter`. `deploy/deploy-bridge.js` does steps 2-5 in two runs, two days apart. With
   a Safe or Timelock administrator (the signer differs from XFN_ADMIN) it sends only the permissionless
   steps and writes the administrator-only calls to `deploy/admin-calls/` as Safe Transaction Builder
   batches -- `scheduleBatch` and `executeBatch` files when the administrator is a TimelockController --
   then stops until they are executed. With `EMERGENCY_SAFE` set it finally grants that Safe the
   token's `BRIDGE_MINTER_PAUSE_ROLE` and the bridge's `GUARDIAN_ROLE` and revokes both from the
   administrator (queued the same way for a Safe or Timelock administrator); `ADMIN_SAFE` names the
   Safe that proposes to a Timelock, recorded in the batch files. It refuses to replace a different
   live minter unless given `--replace-minter`. **The token holds exactly one bridge minter, so each chain can serve exactly one
   route in this version**: connecting one chain to several others needs a different design (one bridge
   serving several counterparts, or a minter registry), not more runs of this script. The role covers inbound
   mints and, through `burnForBridge`, outbound burns, so a bridge without it can complete neither,
   and it brings `FEE_EXEMPT_ROLE` with it so bridging is not charged the transfer fee;
   direct grants and revocations of `BRIDGE_MINTER_ROLE` are disabled. Grant the
   dedicated `BRIDGE_MINTER_PAUSE_ROLE` only to the operators authorized to pause bridge minting.
   Oracle signer accounts
   should have no token/bridge administration authority. The token itself has no mint authority to
   remove: after genesis, only the appointed bridge can issue.
6. Configure fees and exemptions deliberately. Put bridge/token administration behind the Timelock
   where delayed governance is required. Use Timelock operations for distributing the genesis supply,
   fee changes, role changes,
   bridge-minter replacement, chain registration, and bridge unpause; emergency bridge pauses may
   remain on the dedicated pause role.
7. Operate two independently validating signing services and a durable relayer. The contract API
   and tests are implemented here; production signing services, RPC finality monitoring, key custody,
   wallet integration, deployment, and migration are not included, and neither is the counterpart's
   own bridge implementation for a non-EVM route.

### Planned counterparts

The contracts never name a chain: a counterpart is a registry entry under the party layout its
accounts fit, and its burns are referenced by the same rule as everyone else's. Two worked examples
of that mapping, for the counterparts currently planned:

- A chain whose accounts are 32-byte public keys and whose transaction identifiers are 64-byte
  signatures, as on Solana, registers as `RAW32`. A party is the public key as is; a burn is
  referenced by the `sha256` of its transaction signature, with `sourceBurnIndex` the index of the
  burn instruction inside the transaction. The program at that end must verify the same secp256k1
  group certificates under a defined domain; that verification is outside this repository.
- A chain whose accounts are 20-byte identifiers with an optional destination tag, as on the XRP
  Ledger, registers as `TAGGED20`. A party is the account identifier with the tag flag and tag in
  the upper bytes; a burn is referenced by its 32-byte transaction hash with `sourceBurnIndex`
  `0`, because one transaction carries exactly one burn. Where the issuer account both issues the
  token and operates the bridge, the counterpart bridge and token parties are equal, and the
  issuer's signer list may stand in for certificates; that scheme is outside this repository too.
  The XRPL issued-currency format keeps 15 significant digits, so an XRPL deployment should use a
  Multi-Purpose Token or accept rounding; that is an XRPL-side concern the EVM contracts do not see.

Read [the bridge flow reference](docs/bridge.md) for the complete state machines, every revert at
every step, the fee, deadline and cancellation rules, event reconciliation, and the stuck-transfer
decision table.
Read [the hub](docs/hub.md) to connect more than two chains: how it works, how to run it, and what to do
when something goes wrong.
Read [the operator protocol](docs/burn-mint-protocol.md) for receipt validation, exact signing format,
retry behavior and trust assumptions, and [the change audit](docs/burn-mint-audit.md) for verification.
Use the [independent auditor prompt](docs/fortisnet-token-auditor-prompt.md) for a complete security,
governance, accounting, and production-readiness review. The existing HTML presentation was written
against an earlier draft of these contracts and is not deployment guidance for this version.

## Mainnet deployment

FortisNet Token (XFN, 6 decimals) is deployed at the same address on five chains:

**`0xd608fF4B43348891217Aa03AF054D85f8e1BC464`**

| Chain | Chain ID | Explorer | Deployment transaction |
| --- | --- | --- | --- |
| Ethereum | 1 | [Etherscan](https://etherscan.io/token/0xd608fF4B43348891217Aa03AF054D85f8e1BC464) | [`0x525c58de…`](https://etherscan.io/tx/0x525c58deb3b6de5322786c1c274a761838bf9d8bc4d29fde26ac4c5f29cd8446) |
| Base | 8453 | [Basescan](https://basescan.org/token/0xd608fF4B43348891217Aa03AF054D85f8e1BC464) | [`0x8dc5519d…`](https://basescan.org/tx/0x8dc5519ded3e1dd6386efe2a650190685c93402b7f460cdbfe680539e7ac43df) |
| BNB Smart Chain | 56 | [BscScan](https://bscscan.com/token/0xd608fF4B43348891217Aa03AF054D85f8e1BC464) | [`0xf157015a…`](https://bscscan.com/tx/0xf157015a5a59b587fc0e7b91d0145f954382dd2de020e67e0feba49e2e48bcff) |
| Robinhood Chain | 4663 | [Blockscout](https://robinhoodchain.blockscout.com/token/0xd608fF4B43348891217Aa03AF054D85f8e1BC464) | [`0xe9e7ebd0…`](https://robinhoodchain.blockscout.com/tx/0xe9e7ebd086477b19b935c3c2cdcf2fec39be937bb140f23a9eb2ffc4216b13cb) |
| Avalanche C-Chain | 43114 | [Snowtrace](https://snowtrace.io/token/0xd608fF4B43348891217Aa03AF054D85f8e1BC464) | [`0xf549c057…`](https://snowtrace.io/tx/0xf549c05723bd868a606f996c1a0ca2b4fe13b85ad44a74ba1003adbb31b78eb7) |

- **Supply:** 100,000,000 XFN minted to the administrator on each chain at deployment, 500,000,000
  across the five. There is no admin mint; supply changes only through the bridge, which burns on
  one chain and mints on another.
- **Administrator:** `0x297bF464Ff45324D9e9bbDb2e5C59411e5f085bC` on every chain. No bridge minter is
  appointed yet.
- **Source:** verified on Etherscan, Basescan, BscScan and Snowtrace, and as an exact match on
  [Sourcify](https://repo.sourcify.dev/4663/0xd608fF4B43348891217Aa03AF054D85f8e1BC464) for Robinhood
  Chain, which Blockscout reads.
- **Build:** commit `d4529ff0`, salt `FNT v1`, init-code hash
  `0x1dc4fae8c53bdb175c3872824d77a227ae38711ed498666e657fdd808182f1a6`; `deploy/deployments.json`
  holds the full record.
- **Release:** [`xfn-evm-v1.0.0`](https://github.com/FortisNet/contracts/releases/tag/xfn-evm-v1.0.0) tags this source. Commit `d4529ff0` is from the
  repository these contracts lived in before; the source at the tag compiles to the same init code,
  and the release says how to check that.

Only these chains are part of the protocol. The same address on any other chain is not FortisNet
Token (see the replay note below).

## Deterministic multi-chain deployment

`script/DeployFortisNetToken.s.sol` deploys XFN through the canonical CREATE2 factory
(`0x4e59b448...`) so the token lands on the same address on every chain deployed with the same
configuration. `deploy/deploy.js` also checks `deploy/deployments.json` before deploying: it refuses
a second genesis mint on the same network (a testnet rehearsal does not block the mainnet genesis),
and a second token on a chain that already has one (override the latter only deliberately with
`--allow-second-token`). A record file that exists but cannot be parsed stops the run rather than
switching the checks off. Commit `deployments.json` after every deployment; it is the only memory
those checks have.

The creation code is public, so anyone can replay the genesis deployment on another chain where the
factory exists. That mints the genesis supply to the same administrator in a contract nobody else
controls -- no funds move, but it puts an official-looking token at the official address there. Only
the chains listed in `deployments.json` are part of the protocol.

```bash
export XFN_SALT="XFN v1"            # same string on every chain
export XFN_ADMIN=0xYourTimelock      # same address on every chain
export XFN_INITIAL_SUPPLY=2000000000 # whole XFN, genesis chain only; 0 everywhere else

# Print the address and init-code hash without broadcasting.
forge script script/DeployFortisNetToken.s.sol --sig "predict()"

# Deploy. Re-running on an already-deployed chain is a no-op.
forge script script/DeployFortisNetToken.s.sol --rpc-url "$RPC" --broadcast
```

A CREATE2 address is `keccak256(0xff ++ factory ++ salt ++ keccak256(initCode))`. The chain ID is not
an input, so the address matches everywhere provided all three inputs do. Two things break that, and
each produces a different address rather than an error:

- **Constructor arguments are part of the creation code.** They are `admin`, which must be the same
  address everywhere (usually a deterministically deployed Safe or Timelock), and `initialSupply`,
  the one-time genesis mint. `XFN_INITIAL_SUPPLY` is read in whole XFN and is required, so the
  amount is always a deliberate decision. Because it is part of the creation code, the genesis chain
  (non-zero supply) and the zero-supply chains land on two different addresses; all zero-supply
  chains still share one. The bridge pairs tokens by address per route, so this is a naming
  difference, not a functional one.
- **Build settings are part of the creation code**, through the metadata hash: compiler version,
  optimizer runs and `evm_version`. Deploy every chain from the same commit and the same
  `foundry.toml`. Changing `solc_version`, `optimizer_runs` or `evm_version` after the first
  deployment means later chains no longer match.
- **The factory must exist on the chain.** It is absent on a few; the script reverts with
  `Create2FactoryMissing` rather than silently falling back to a nonce-derived address.

Verify the printed `initCodeHash` is identical on every chain before broadcasting to any of them.
Note that the same address across chains is a convenience, not a security property: each deployment is
an independent token with its own supply, roles and replay keys.

### Deploying the 100M-per-chain set: `deploy/deploy-all.js`

`node deploy/deploy-all.js` deploys the token to Ethereum, Base, BNB Smart Chain, Robinhood Chain and
Avalanche C-Chain, minting 100,000,000 XFN to `XFN_ADMIN` on each (500M across the five), and
verifies the source on each chain's explorer. It is `deploy.js` with those chains, that supply,
`--genesis-each-chain` and `--require-verify` fixed. Before anything is broadcast it checks, for every
chain: the RPC and the CREATE2 factory, that the deployer can pay for the deployment, and that the
explorer will accept verification -- the Etherscan key is tested per chain (Base and BNB need a paid
plan), Avalanche uses Routescan (Snowtrace) and Robinhood Chain uses Sourcify, both keyless. Any
failure stops the run with a list of everything to fix. Run `--dry-run` first, and `testnet` to
rehearse on the five testnets.

Hyperliquid (HyperEVM) is not part of this set, but `deploy.js` can target it. A deployment there only
fits in HyperEVM's big blocks, so the deployer must opt in first: the preflight checks this with
`eth_usingBigBlocks`, and `node deploy/hyperliquid-big-blocks.js on` performs the opt-in with the
deployer key (`status` shows the setting, `off` reverts it). The address must already exist on
HyperCore, which the helper checks before signing. Deploy from a committed tree so every chain builds identical code.

### Driving it across the five chains

`deploy/deploy.js` runs that script against Ethereum, BNB Smart Chain, Base, Avalanche and
Hyperliquid (or any subset, or their testnets) from one command. It has no dependencies -- Node 20+
and Foundry are the whole toolchain.

```bash
install -m 600 deploy/.env.example deploy/.env  # only for a new installation

node deploy/deploy.js --list                    # the chain registry and the endpoints in use
node deploy/deploy.js --dry-run                 # preflight and simulate everywhere, broadcast nothing
node deploy/deploy.js                           # deploy to all five mainnets
node deploy/deploy.js base avalanche --verify   # a subset, with source verification
node deploy/deploy.js testnet                   # Sepolia, BNB testnet, Base Sepolia, Fuji, HyperEVM testnet
```

`testnet` and `mainnet` select a network rather than a chain list, so they combine with named
chains instead of replacing them:

| Command | Deploys to |
| --- | --- |
| `deploy.js` | the five mainnets |
| `deploy.js testnet` | the five testnets |
| `deploy.js base` | Base |
| `deploy.js base testnet` | Base Sepolia |
| `deploy.js fuji` | Fuji, as named |
| `deploy.js fuji mainnet` | Avalanche C-Chain |

Naming a chain without a network keyword takes it as given, so a bare `fuji` stays on Fuji rather
than being read as a request for Avalanche C-Chain. Naming both a mainnet and a testnet chain in one
run is refused: one address across several chains is the point, and half of them being testnets is
not a deployment anyone means to make. `--testnet` and `--mainnet` are accepted as flags for the
same thing.

It does not build the deployment transaction itself. Doing that in JavaScript would mean a second
path to the creation code, and any drift from what `forge` builds moves the address rather than
raising an error, so it shells out to the same `forge script` invocation shown above and confines
itself to what forge does not do:

- **One preflight pass before the first broadcast.** Per chain: the endpoint really serves the chain
  ID it is configured for, the CREATE2 factory exists there, the deployer's native balance covers the
  deployment, the token is not already deployed, and the chain's current block gas limit can hold the
  deployment. A five-chain run therefore fails on chain five before it has spent anything on chain
  one.
  - The balance check errors below `eth_gasPrice x 6.5M gas`, which is where a node really does
    refuse the transaction for insufficient funds, and warns between that and the same figure with
    the base fee doubled, which is headroom rather than cost: unused gas is refunded.
  - The block gas limit is the check that matters on HyperEVM. Its small blocks are too small for
    this contract, so the deployer has to opt into big blocks (`evmUserModify` with
    `usingBigBlocks: true`) or the transaction is accepted and then never included.
- **Asserting the address is the same everywhere**, which is the property the deployment exists to
  produce, and refusing to run under a non-default `FOUNDRY_PROFILE`, which would silently move it.
- **Recording the result** in `deploy/deployments.json`, keyed by deployed address, with the chain,
  transaction hash and source commit.

Re-running is safe: the Solidity script is idempotent, and the preflight skips chains that already
have the token, so an interrupted run continues by re-running the same command.

The deployer account pays gas on every chain and needs a balance on each. It holds no role in the
token afterwards -- `XFN_ADMIN` is the only privileged address, and the deployed address does not
depend on who signs.

Import the signer once with `cast wallet import deployer --interactive` and set
`XFN_KEYSTORE_ACCOUNT=deployer` in `deploy/.env`. Foundry prompts for the
password locally. The helpers reject plaintext keys, seed phrases and
keystore passwords. Keep validator credentials separate. If migrating an
old file, verify access to each encrypted account and its backup before
removing the corresponding plaintext value. Do not put a .env file at the
project or repository root. Foundry reads those files automatically.

Run `node --test deploy/security.test.js` to check the helper boundaries
without a live network or signing credentials.

## Build and test

```bash
cd token/evm
forge build
forge test -vv
```

The repository includes OpenZeppelin Contracts v5.4.0 and forge-std v1.16.2
under [lib/](lib/). Keep the nested dependencies in place. Foundry includes
their import remappings in the compiler metadata, which affects the
deployment bytecode and `initCodeHash`.

These contracts target **Cancun-and-later chains only**. `foundry.toml` pins `evm_version = "cancun"`
because OpenZeppelin uses MCOPY and TSTORE/TLOAD in code that an upgrade or a new import could pull
into the build, at which point an earlier target stops compiling. Confirm a chain's EVM version before
deploying to it or announcing support; several L2s and sidechains lag mainnet.

Tests cover token and generic escrow behavior, both bridge directions, independent thresholds,
receipt/domain binding, replay, deadline races, fee accounting, retry after token failures and
validator rotation, supply checkpoints, fuzzed lifecycle outcomes, and randomized stateful supply
and escrow-accounting invariants. Synthetic receipt fixtures do not test real chain consensus or RPCs.

`test/InterledgerBridgeFlow.t.sol` walks the bridge flow end to end with every bridge and token
event asserted in order: `TransferLocked`, `TransferRegistered`, `TransferProcessing`, `TransferBurned`
with the token's `BridgeBurn`, and `TransferMinted` with the token's `BridgeMint` and, under a fee,
`BridgeFeeCollected`. It does so in both directions, reconciles `BridgeBurn` and `BridgeMint` one to
one by transfer ID from recorded logs alone, and then covers the cancellation paths with their events
and finality: refund after `refundAfter`, cancellation at `burnBefore` with the destination's
`RegistryCancelled` mirror, the terminal states nothing can move out of, mints stranded by a bridge
pause or a lowered limit and how each recovers, and the token refusing to
mint the same source burn twice under a different transfer ID.

`test/FortisNetTokenAccess.t.sol` holds the token's systematic negative tests: an access-control
matrix that calls every role-gated entry point from an account without the role, including a fuzzed
caller, and asserts the exact revert data; cross-role checks that no operational role carries
another's powers; and ABI-level rejection of malformed calldata, meaning values too wide for their
declared type, address words with bits set above 160, bool words other than 0 or 1, truncated
calldata, and unknown selectors. One test documents the limit of that layer: the ABI has no runtime
types, so a string passed where a number or address is expected decodes as its offset word and no
contract can detect it. Typed clients are the only defence there.

Coverage of `FortisNetToken.sol` is complete except for two constructor lines that are unreachable
by design: the zero-administrator check, which OpenZeppelin rejects first, and the constant-folded
fee-product assert, which exists to fail deployment if the constants are ever changed.
