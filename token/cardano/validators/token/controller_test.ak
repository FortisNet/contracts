//// Runs the controller on whole transactions: each valid one, and the same with one thing wrong.

use aiken/crypto.{ScriptHash}
use aiken/interval
use aiken/merkle_patricia_forestry as forestry
use aiken/primitive/bytearray
use cardano/address.{Address, Credential, Script, VerificationKey}
use cardano/assets.{Assets}
use cardano/transaction.{
  DatumHash, InlineDatum, Input, NoDatum, Output, OutputReference, Transaction,
  Withdraw, placeholder,
}
use token/controller
use xfn/token/fixtures
use xfn/token/names
use xfn/token/types.{
  ActivateController, Announce, Authorization, BridgeAction, BridgeBurn,
  BridgeMint, ByController, CancelController, Cip68Datum, ClearMinter,
  ControllerAdmin, ControllerProposal, ControllerRedeemer, ControllerState,
  CreateToken, FromBridge, HolderBurn, LowerMaxBridgeMint, MaxBridgeMint, Minter,
  Pause, Pending, ProposeController, RecoverFromController, SetBridgeFee,
  SetPauser, Unpause,
}

const policy: ScriptHash = bytearray.replicate(28, 0xc0)

const minter: ScriptHash = bytearray.replicate(28, 0xb0)

const admin_key = bytearray.replicate(28, 0xad)

const pauser_key = bytearray.replicate(28, 0x9a)

const new_key = bytearray.replicate(28, 0x11)

const seed =
  OutputReference {
    transaction_id: bytearray.replicate(32, 0x5e),
    output_index: 0,
  }

const state_reference =
  OutputReference {
    transaction_id: bytearray.replicate(32, 0x57),
    output_index: 0,
  }

const alice = address.from_verification_key(bytearray.replicate(28, 0xa1))

const bob = address.from_verification_key(bytearray.replicate(28, 0xb2))

const treasury = address.from_verification_key(bytearray.replicate(28, 0x7e))

const id = bytearray.replicate(32, 0x1d)

const million = 1_000_000_000_000

const state =
  ControllerState {
    admin: VerificationKey(admin_key),
    pauser: VerificationKey(pauser_key),
    supply: 10 * million,
    minter: Some(minter),
    max_bridge_mint: million,
    bridge_fee_bps: 100,
    treasury: Some(treasury),
    paused: False,
    minted: forestry.root(forestry.empty),
    pending: [],
  }

fn output(address: Address, value: Assets, datum: Data) -> Output {
  Output { address, value, datum: InlineDatum(datum), reference_script: None }
}

fn state_value() -> Assets {
  assets.from_lovelace(5_000_000) |> assets.add(policy, names.controller, 1)
}

fn state_input(state: ControllerState) -> Input {
  Input {
    output_reference: state_reference,
    output: output(address.from_script(policy), state_value(), state),
  }
}

fn state_output(state: ControllerState) -> Output {
  output(address.from_script(policy), state_value(), state)
}

fn xfn(quantity: Int) -> Assets {
  assets.from_asset(policy, names.xfn, quantity)
}

fn spend(redeemer: ControllerRedeemer, tx: Transaction) -> Bool {
  controller.controller.spend(seed, "", None, redeemer, state_reference, tx)
}

// ---------------------------------------------------------------- creation

const first_state =
  ControllerState {
    ..state,
    pauser: VerificationKey(admin_key),
    minter: None,
    bridge_fee_bps: 0,
    treasury: None,
  }

fn creation(first: ControllerState) -> Transaction {
  Transaction {
    ..placeholder,
    inputs: [
      Input {
        output_reference: seed,
        output: output(alice, assets.from_lovelace(1), 0),
      },
    ],
    outputs: [
      state_output(first),
      output(
        address.from_script(policy),
        assets.from_asset(policy, names.metadata, 1),
        metadata_datum(1),
      ),
      output(alice, xfn(first.supply), 0),
    ],
    mint: xfn(first.supply)
      |> assets.add(policy, names.metadata, 1)
      |> assets.add(policy, names.controller, 1),
  }
}

/// What wallets read, in the form of CIP-68.
fn metadata_datum(version: Int) -> Cip68Datum {
  let said: Pairs<ByteArray, ByteArray> = [Pair("name", "XFN")]
  let nothing: Data = Void
  Cip68Datum { metadata: said, version, extra: nothing }
}

fn create(tx: Transaction) -> Bool {
  controller.controller.mint(seed, "", CreateToken, policy, tx)
}

test creates_the_token() {
  create(creation(first_state))
}

test creates_only_once() {
  !create(Transaction { ..creation(first_state), inputs: [state_input(state)] })
}

test creates_only_a_clean_state() {
  let other = bytearray.replicate(32, 9)
  and {
    !create(creation(ControllerState { ..first_state, supply: 0 })),
    !create(creation(ControllerState { ..first_state, supply: 2001 * million })),
    !create(creation(ControllerState { ..first_state, minter: Some(minter) })),
    !create(creation(ControllerState { ..first_state, minted: other })),
    !create(creation(ControllerState { ..first_state, bridge_fee_bps: 1 })),
    !create(creation(ControllerState { ..first_state, max_bridge_mint: 5 })),
    !create(
      creation(
        ControllerState {
          ..first_state,
          admin: Script(policy),
          pauser: Script(policy),
        },
      ),
    ),
    !create(creation(ControllerState { ..first_state, supply: -5 })),
    !create(
      creation(
        ControllerState {
          ..first_state,
          pending: [Pending { proposal: Minter(minter), ready_at: 0 }],
        },
      ),
    ),
  }
}

test creates_no_more_than_the_state_says() {
  let tx = creation(first_state)
  and {
    !create(Transaction { ..tx, mint: assets.merge(tx.mint, xfn(1)) }),
    !create(Transaction { ..tx, mint: assets.add(tx.mint, policy, "other", 1) }),
    !create(
      Transaction {
        ..tx,
        mint: assets.add(tx.mint, policy, names.controller, 1),
      },
    ),
  }
}

test creates_the_state_only_at_the_script() {
  let tx = creation(first_state)
  expect [first, ..rest] = tx.outputs
  !create(
    Transaction { ..tx, outputs: [Output { ..first, address: alice }, ..rest] },
  )
}

// ---------------------------------------------------------------- minting policy

test holders_can_burn() {
  let tx = Transaction { ..placeholder, mint: xfn(-5) }
  controller.controller.mint(seed, "", HolderBurn, policy, tx)
}

test holders_cannot_mint() {
  let mint = fn(value) {
    controller.controller.mint(
      seed,
      "",
      HolderBurn,
      policy,
      Transaction { ..placeholder, mint: value },
    )
  }
  and {
    !mint(xfn(5)),
    !mint(assets.from_asset(policy, names.controller, -1)),
    !mint(assets.from_asset(policy, "other", -1)),
    !mint(xfn(-5) |> assets.add(policy, "other", 1)),
  }
}

test nothing_is_minted_without_the_state() {
  let tx = Transaction { ..placeholder, mint: xfn(5) }
  // Showing the state without spending it runs no check of the amounts.
  let shown = Transaction { ..tx, reference_inputs: [state_input(state)] }
  and {
    !controller.controller.mint(seed, "", ByController, policy, tx),
    !controller.controller.mint(seed, "", ByController, policy, shown),
    controller.controller.mint(
      seed,
      "",
      ByController,
      policy,
      Transaction { ..tx, inputs: [state_input(state)] },
    ),
  }
}

// ---------------------------------------------------------------- bridge

const minting =
  BridgeMint {
    transfer_id: id,
    source_chain_id: 1,
    burn_reference: bytearray.replicate(32, 0xd1),
    burn_index: 4,
    recipient: alice,
    amount: 1000,
    minimum_recipient_amount: 990,
  }

/// The record after `minting`, from the JavaScript library, is checked by the live test; here only its use matters.
fn after_mint(state: ControllerState) -> (ControllerState, ControllerRedeemer) {
  let burn = #"0000000000000000000000000000000000000000000000000000000000000001"
    |> bytearray.concat(bytearray.replicate(32, 0xd1))
    |> bytearray.concat(bytearray.from_int_big_endian(4, 32))
    |> crypto.blake2b_256
  let one = forestry.empty |> forestry.insert(names.transfer_key(id), burn, [])
  // The proof that a second key is new names the first one.
  let path = crypto.blake2b_256(names.transfer_key(id))
  let proof = [
    forestry.Leaf { skip: 0, key: path, value: crypto.blake2b_256(burn) },
  ]
  let two = one |> forestry.insert(names.burn_key(burn), id, proof)
  (
    ControllerState {
      ..state,
      supply: state.supply + 1000,
      minted: forestry.root(two),
    },
    FromBridge { action: minting, proofs: [[], proof] },
  )
}

fn asked(tx: Transaction, action: BridgeAction) -> Transaction {
  let authorization: Data = Authorization { action, witness: 0 }
  let request: Pairs<transaction.ScriptPurpose, Data> = [
    Pair(Withdraw(Script(minter)), authorization),
  ]
  Transaction { ..tx, redeemers: request }
}

fn mint_transaction(before: ControllerState, fee: Int) -> Transaction {
  let (next, _) = after_mint(before)
  Transaction {
    ..placeholder,
    inputs: [state_input(before)],
    outputs: [
      state_output(next),
      output(alice, xfn(1000 - fee), id),
      output(treasury, xfn(fee), id),
    ],
    mint: xfn(1000),
  }
    |> asked(minting)
}

fn mint_from(before: ControllerState, tx: Transaction) -> Bool {
  spend(after_mint(before).2nd, tx)
}

test mints_for_the_bridge() {
  mint_from(state, mint_transaction(state, 10))
}

test mints_without_a_fee() {
  let free = ControllerState { ..state, bridge_fee_bps: 0, treasury: None }
  mint_from(free, mint_transaction(free, 0))
}

test the_treasury_pays_no_fee() {
  let own = ControllerState { ..state, treasury: Some(alice) }
  mint_from(own, mint_transaction(own, 0))
}

test mints_up_to_the_cap() {
  let full = ControllerState { ..state, supply: 2_000_000_000_000_000 - 1000 }
  mint_from(full, mint_transaction(full, 10))
}

test mints_nothing_above_the_cap() fail {
  let full = ControllerState { ..state, supply: 2_000_000_000_000_000 - 999 }
  mint_from(full, mint_transaction(full, 10))
}

test mints_nothing_above_the_limit() fail {
  let low = ControllerState { ..state, max_bridge_mint: 999 }
  mint_from(low, mint_transaction(low, 10))
}

test mints_nothing_while_paused() fail {
  let paused = ControllerState { ..state, paused: True }
  mint_from(paused, mint_transaction(paused, 10))
}

test mints_nothing_without_a_minter() fail {
  let unset = ControllerState { ..state, minter: None }
  mint_from(unset, mint_transaction(unset, 10))
}

test mints_nothing_unless_the_bridge_runs() fail {
  mint_from(state, Transaction { ..mint_transaction(state, 10), redeemers: [] })
}

test mints_nothing_the_bridge_did_not_ask() fail {
  let other = BridgeBurn {
    transfer_id: id,
    destination_chain_id: 1,
    amount: 1000,
  }
  mint_from(state, asked(mint_transaction(state, 10), other))
}

test mints_no_extra_xfn() {
  let tx = mint_transaction(state, 10)
  !mint_from(state, Transaction { ..tx, mint: xfn(1001) })
}

test mints_no_second_state() {
  let tx = mint_transaction(state, 10)
  !mint_from(
    state,
    Transaction { ..tx, mint: assets.add(tx.mint, policy, names.controller, 1) },
  )
}

test the_recipient_is_paid_in_full() fail {
  mint_from(state, mint_transaction(state, 11))
}

test the_treasury_is_paid_in_full() fail {
  let tx = mint_transaction(state, 10)
  expect [first, second, _] = tx.outputs
  mint_from(
    state,
    Transaction { ..tx, outputs: [first, second, output(alice, xfn(10), id)] },
  )
}

test a_payment_without_the_mark_does_not_count() fail {
  let tx = mint_transaction(state, 10)
  expect [first, _, third] = tx.outputs
  mint_from(
    state,
    Transaction {
      ..tx,
      outputs: [first, output(alice, xfn(990), "other"), third],
    },
  )
}

test a_payment_carries_nothing_else() fail {
  let tx = mint_transaction(state, 10)
  expect [first, _, third] = tx.outputs
  let stuffed = xfn(990) |> assets.add(minter, "junk", 1)
  mint_from(
    state,
    Transaction { ..tx, outputs: [first, output(alice, stuffed, id), third] },
  )
}

test the_minimum_is_kept() fail {
  let dear = ControllerState { ..state, bridge_fee_bps: 200 }
  mint_from(dear, mint_transaction(dear, 20))
}

test nothing_is_minted_twice() fail {
  let (next, redeemer) = after_mint(state)
  spend(redeemer, mint_transaction(next, 10))
}

test the_next_state_is_exact() {
  let tx = mint_transaction(state, 10)
  let (next, redeemer) = after_mint(state)
  expect [_, ..rest] = tx.outputs
  let with = fn(output) {
    spend(redeemer, Transaction { ..tx, outputs: [output, ..rest] })
  }
  let good = state_output(next)
  and {
    with(good),
    !with(state_output(state)),
    !with(state_output(ControllerState { ..next, supply: next.supply - 1 })),
    !with(
      state_output(ControllerState { ..next, admin: VerificationKey(new_key) }),
    ),
    !with(state_output(ControllerState { ..next, minted: state.minted })),
    !with(Output { ..good, address: alice }),
    !with(Output { ..good, reference_script: Some(minter) }),
    !with(Output { ..good, value: assets.add(good.value, minter, "junk", 1) }),
    // Nobody may take ada out of it.
    !with(
      Output { ..good, value: assets.from_asset(policy, names.controller, 1) },
    ),
  }
}

fn burning(amount: Int) -> (BridgeAction, Transaction) {
  let action = BridgeBurn { transfer_id: id, destination_chain_id: 1, amount }
  (
    action,
    Transaction {
      ..placeholder,
      inputs: [state_input(state)],
      outputs: [
        state_output(ControllerState { ..state, supply: state.supply - amount }),
      ],
      mint: xfn(-amount),
    }
      |> asked(action),
  )
}

test burns_for_the_bridge() {
  let (action, tx) = burning(1000)
  spend(FromBridge { action, proofs: [] }, tx)
}

test burns_exactly_what_was_asked() {
  let (action, tx) = burning(1000)
  and {
    !spend(
      FromBridge { action, proofs: [] },
      Transaction { ..tx, mint: xfn(-999) },
    ),
    !spend(
      FromBridge { action, proofs: [] },
      Transaction { ..tx, mint: assets.zero },
    ),
  }
}

test a_negative_burn_is_no_mint() fail {
  let (action, tx) = burning(-1000)
  spend(FromBridge { action, proofs: [] }, tx)
}

// ---------------------------------------------------------------- governance

const now = 1_000_000

const day = 86_400_000

fn change(
  before: ControllerState,
  after: ControllerState,
  signers: List<ByteArray>,
  from: Int,
) -> Transaction {
  Transaction {
    ..placeholder,
    inputs: [state_input(before)],
    outputs: [state_output(after)],
    extra_signatories: signers,
    validity_range: interval.between(from, from + 999),
  }
}

fn waiting(proposal: ControllerProposal) -> ControllerState {
  ControllerState {
    ..state,
    pending: [Pending { proposal, ready_at: now + 1000 + 2 * day }],
  }
}

fn proposes(proposal: ControllerProposal, signers: List<ByteArray>) -> Bool {
  spend(
    ProposeController(proposal),
    change(state, waiting(proposal), signers, now),
  )
}

test the_administrator_proposes() {
  and {
    proposes(ControllerAdmin(VerificationKey(new_key)), [admin_key]),
    proposes(Minter(new_key), [admin_key]),
    proposes(MaxBridgeMint(2 * million), [admin_key]),
  }
}

test nobody_else_proposes() fail {
  proposes(Minter(new_key), [pauser_key])
}

test the_policy_is_no_minter() fail {
  proposes(Minter(policy), [admin_key])
}

test the_minter_is_no_administrator() fail {
  proposes(ControllerAdmin(Script(minter)), [admin_key])
}

test raising_means_raising() fail {
  proposes(MaxBridgeMint(million), [admin_key])
}

test no_limit_above_the_cap() fail {
  proposes(MaxBridgeMint(2_000_000_000_000_001), [admin_key])
}

test the_delay_is_two_days() {
  let proposal = Minter(new_key)
  let early = ControllerState {
    ..state,
    pending: [Pending { proposal, ready_at: now + 999 + 2 * day }],
  }
  !spend(ProposeController(proposal), change(state, early, [admin_key], now))
}

test a_proposal_replaces_one_of_its_kind() {
  let other = Pending { proposal: MaxBridgeMint(2 * million), ready_at: 5 }
  let before = ControllerState {
    ..state,
    pending: [Pending { proposal: Minter(admin_key), ready_at: 5 }, other],
  }
  let proposal = Minter(new_key)
  let after = ControllerState {
    ..state,
    pending: [Pending { proposal, ready_at: now + 1000 + 2 * day }, other],
  }
  spend(ProposeController(proposal), change(before, after, [admin_key], now))
}

fn activates(
  proposal: ControllerProposal,
  after: ControllerState,
  signers: List<ByteArray>,
  from: Int,
) -> Bool {
  spend(
    ActivateController(controller_kind(proposal)),
    change(waiting(proposal), after, signers, from),
  )
}

fn controller_kind(proposal: ControllerProposal) -> Int {
  when proposal is {
    ControllerAdmin(_) -> 0
    Minter(_) -> 1
    MaxBridgeMint(_) -> 2
  }
}

const ready = now + 1000 + 2 * day

test anyone_activates_when_ready() {
  and {
    activates(
      Minter(new_key),
      ControllerState { ..state, minter: Some(new_key) },
      [],
      ready,
    ),
    activates(
      MaxBridgeMint(2 * million),
      ControllerState { ..state, max_bridge_mint: 2 * million },
      [],
      ready + 7 * day - 1000,
    ),
  }
}

test not_before_it_is_ready() fail {
  activates(
    Minter(new_key),
    ControllerState { ..state, minter: Some(new_key) },
    [],
    ready - 1,
  )
}

test not_after_its_window() fail {
  activates(
    Minter(new_key),
    ControllerState { ..state, minter: Some(new_key) },
    [],
    ready + 7 * day,
  )
}

test not_without_a_time() fail {
  let tx = change(
    waiting(Minter(new_key)),
    ControllerState { ..state, minter: Some(new_key) },
    [],
    ready,
  )
  spend(
    ActivateController(1),
    Transaction { ..tx, validity_range: interval.everything },
  )
}

test a_new_administrator_signs() {
  let new = VerificationKey(new_key)
  activates(
    ControllerAdmin(new),
    ControllerState { ..state, admin: new },
    [new_key],
    ready,
  )
}

test a_new_administrator_has_to_sign() fail {
  let new = VerificationKey(new_key)
  activates(
    ControllerAdmin(new),
    ControllerState { ..state, admin: new },
    [admin_key],
    ready,
  )
}

test a_handover_leaves_the_old_administrator_nothing() {
  let new = VerificationKey(new_key)
  let old = VerificationKey(admin_key)
  let before = ControllerState {
    ..state,
    pauser: old,
    pending: [
      Pending { proposal: Minter(admin_key), ready_at: ready },
      Pending { proposal: ControllerAdmin(new), ready_at: ready },
    ],
  }
  let after = ControllerState { ..state, admin: new, pauser: new, pending: [] }
  spend(ActivateController(0), change(before, after, [new_key], ready))
}

test the_pauser_cancels() {
  spend(
    CancelController(1),
    change(waiting(Minter(new_key)), state, [pauser_key], now),
  )
}

test a_stranger_does_not_cancel() fail {
  spend(
    CancelController(1),
    change(waiting(Minter(new_key)), state, [new_key], now),
  )
}

test nothing_to_cancel() fail {
  let before = waiting(Minter(new_key))
  spend(CancelController(2), change(before, before, [pauser_key], now))
}

fn sets(
  redeemer: ControllerRedeemer,
  after: ControllerState,
  signer: ByteArray,
) -> Bool {
  spend(redeemer, change(state, after, [signer], now))
}

test immediate_changes() {
  let new = VerificationKey(new_key)
  and {
    sets(
      LowerMaxBridgeMint(5),
      ControllerState { ..state, max_bridge_mint: 5 },
      admin_key,
    ),
    sets(ClearMinter, ControllerState { ..state, minter: None }, admin_key),
    sets(
      SetBridgeFee { fee_bps: 200, treasury: Some(alice) },
      ControllerState { ..state, bridge_fee_bps: 200, treasury: Some(alice) },
      admin_key,
    ),
    sets(
      SetBridgeFee { fee_bps: 0, treasury: None },
      ControllerState { ..state, bridge_fee_bps: 0, treasury: None },
      admin_key,
    ),
    sets(SetPauser(new), ControllerState { ..state, pauser: new }, admin_key),
    sets(Pause, ControllerState { ..state, paused: True }, pauser_key),
    sets(Pause, ControllerState { ..state, paused: True }, admin_key),
    spend(Unpause, change(paused, state, [admin_key], now)),
  }
}

test the_pauser_does_not_unpause() fail {
  spend(Unpause, change(paused, state, [pauser_key], now))
}

test the_pauser_sets_no_fee() fail {
  sets(
    SetBridgeFee { fee_bps: 0, treasury: None },
    ControllerState { ..state, bridge_fee_bps: 0, treasury: None },
    pauser_key,
  )
}

test the_pauser_appoints_nobody() fail {
  let new = VerificationKey(new_key)
  sets(SetPauser(new), ControllerState { ..state, pauser: new }, pauser_key)
}

test the_pauser_clears_no_minter() fail {
  sets(ClearMinter, ControllerState { ..state, minter: None }, pauser_key)
}

test lowering_means_lowering() fail {
  sets(LowerMaxBridgeMint(million), state, admin_key)
}

test the_fee_is_at_most_two_percent() fail {
  sets(
    SetBridgeFee { fee_bps: 201, treasury: Some(treasury) },
    ControllerState { ..state, bridge_fee_bps: 201 },
    admin_key,
  )
}

test a_fee_needs_a_treasury() fail {
  sets(
    SetBridgeFee { fee_bps: 1, treasury: None },
    ControllerState { ..state, bridge_fee_bps: 1, treasury: None },
    admin_key,
  )
}

test governance_mints_nothing() {
  let tx = change(
    state,
    ControllerState { ..state, paused: True },
    [admin_key],
    now,
  )
  !spend(Pause, Transaction { ..tx, mint: xfn(1) })
}

test a_script_administers_by_taking_part() {
  let multisig: Credential = Script(bytearray.replicate(28, 0x33))
  let before = ControllerState { ..state, admin: multisig, paused: True }
  let tx = change(before, ControllerState { ..before, paused: False }, [], now)
  let spent = Input {
    output_reference: seed,
    output: output(
      Address { payment_credential: multisig, stake_credential: None },
      assets.from_lovelace(1),
      0,
    ),
  }
  and {
    spend(Unpause, Transaction { ..tx, withdrawals: [Pair(multisig, 0)] }),
    spend(Unpause, Transaction { ..tx, inputs: [spent, ..tx.inputs] }),
  }
}

test a_script_has_to_take_part() fail {
  let multisig: Credential = Script(bytearray.replicate(28, 0x33))
  let before = ControllerState { ..state, admin: multisig, paused: True }
  // Its hash among the signers, or its output merely shown, proves nothing.
  let tx = change(
    before,
    ControllerState { ..before, paused: False },
    [bytearray.replicate(28, 0x33)],
    now,
  )
  let shown = Input {
    output_reference: seed,
    output: output(
      Address { payment_credential: multisig, stake_credential: None },
      assets.from_lovelace(1),
      0,
    ),
  }
  spend(Unpause, Transaction { ..tx, reference_inputs: [shown] })
}

// ---------------------------------------------------------------- recovery

fn recovers(value: Assets, signer: ByteArray) -> Bool {
  let lost = Output {
    address: address.from_script(policy),
    value,
    datum: NoDatum,
    reference_script: None,
  }
  let tx = Transaction {
    ..placeholder,
    inputs: [Input { output_reference: seed, output: lost }],
    reference_inputs: [state_input(state)],
    extra_signatories: [signer],
  }
  controller.controller.spend(seed, "", None, RecoverFromController, seed, tx)
}

test recovers_what_was_sent_by_mistake() {
  and {
    recovers(xfn(5), admin_key),
    !recovers(xfn(5), pauser_key),
    !recovers(state_value(), admin_key),
    !recovers(assets.from_asset(policy, names.metadata, 1), admin_key),
  }
}

test a_false_state_is_worth_nothing() fail {
  // An output at the script with a well-formed datum but without the token that marks the state.
  let forged = state_output(
    ControllerState { ..state, admin: VerificationKey(new_key) },
  )
  let tx = Transaction {
    ..placeholder,
    inputs: [
      Input {
        output_reference: state_reference,
        output: Output { ..forged, value: xfn(5) },
      },
    ],
    outputs: [forged],
    extra_signatories: [new_key],
  }
  spend(Unpause, tx)
}

// ---------------------------------------------------------------- malformed transactions

const paused = ControllerState { ..state, paused: True }

fn pausing() -> Transaction {
  change(state, paused, [admin_key], now)
}

/// The same with another output in the place of the state that is spent.
fn pausing_from(spent: Output) -> Transaction {
  Transaction {
    ..pausing(),
    inputs: [Input { output_reference: state_reference, output: spent }],
  }
}

test the_state_is_among_the_inputs() fail {
  controller.controller.spend(seed, "", None, Pause, seed, pausing())
}

test the_state_is_at_a_script() fail {
  spend(Pause, pausing_from(output(alice, state_value(), state)))
}

test the_state_has_a_datum() fail {
  spend(Pause, pausing_from(Output { ..state_output(state), datum: NoDatum }))
}

test the_state_is_well_formed() fail {
  spend(
    Pause,
    pausing_from(output(address.from_script(policy), state_value(), "state")),
  )
}

test the_state_goes_on() fail {
  spend(Pause, Transaction { ..pausing(), outputs: [] })
}

fn creation_with(first: Output) -> Transaction {
  let tx = creation(first_state)
  expect [_, ..rest] = tx.outputs
  Transaction { ..tx, outputs: [first, ..rest] }
}

test creates_a_state_with_a_datum() fail {
  create(creation_with(Output { ..state_output(first_state), datum: NoDatum }))
}

test creates_a_well_formed_state() fail {
  create(
    creation_with(output(address.from_script(policy), state_value(), "state")),
  )
}

fn recovers_with(holder: Output) -> Bool {
  let lost = Output {
    address: address.from_script(policy),
    value: xfn(5),
    datum: NoDatum,
    reference_script: None,
  }
  let tx = Transaction {
    ..placeholder,
    inputs: [Input { output_reference: seed, output: lost }],
    reference_inputs: [
      Input { output_reference: state_reference, output: holder },
    ],
    extra_signatories: [admin_key],
  }
  controller.controller.spend(seed, "", None, RecoverFromController, seed, tx)
}

test recovering_reads_the_state() {
  recovers_with(state_output(state))
}

test recovering_needs_a_state_with_a_datum() fail {
  recovers_with(Output { ..state_output(state), datum: NoDatum })
}

test recovering_needs_a_well_formed_state() fail {
  recovers_with(output(address.from_script(policy), state_value(), "state"))
}

test the_bridge_asks_in_the_agreed_form() fail {
  let nonsense: Data = 0
  let request: Pairs<transaction.ScriptPurpose, Data> = [
    Pair(Withdraw(Script(minter)), nonsense),
  ]
  mint_from(
    state,
    Transaction { ..mint_transaction(state, 10), redeemers: request },
  )
}

/// A mint that differs from `minting` only in who is paid.
fn mints_to(recipient: Address) -> Bool {
  let action = BridgeMint {
    transfer_id: id,
    source_chain_id: 1,
    burn_reference: bytearray.replicate(32, 0xd1),
    burn_index: 4,
    recipient,
    amount: 1000,
    minimum_recipient_amount: 990,
  }
  let (next, redeemer) = after_mint(state)
  expect FromBridge { proofs, .. } = redeemer
  let tx = Transaction {
    ..placeholder,
    inputs: [state_input(state)],
    outputs: [
      state_output(next),
      output(recipient, xfn(990), id),
      output(treasury, xfn(10), id),
    ],
    mint: xfn(1000),
  }
    |> asked(action)
  spend(FromBridge { action, proofs }, tx)
}

test mints_to_whoever_the_bridge_names() {
  mints_to(bob)
}

test mints_nothing_to_the_policy() fail {
  mints_to(address.from_script(policy))
}

test mints_nothing_to_the_bridge() fail {
  mints_to(address.from_script(minter))
}

test a_mint_proves_that_it_is_new() fail {
  spend(FromBridge { action: minting, proofs: [] }, mint_transaction(state, 10))
}

test only_the_administrator_lowers_the_limit() fail {
  sets(
    LowerMaxBridgeMint(5),
    ControllerState { ..state, max_bridge_mint: 5 },
    pauser_key,
  )
}

test no_minter_to_clear() fail {
  let unset = ControllerState { ..state, minter: None }
  spend(ClearMinter, change(unset, unset, [admin_key], now))
}

test the_pauser_is_a_possible_account() fail {
  let nobody = VerificationKey("short")
  sets(
    SetPauser(nobody),
    ControllerState { ..state, pauser: nobody },
    admin_key,
  )
}

test a_stranger_does_not_pause() fail {
  sets(Pause, paused, new_key)
}

test nothing_waits_to_be_activated() fail {
  spend(ActivateController(1), change(state, state, [], ready))
}

test a_bridge_appointed_meanwhile_does_not_become_administrator() fail {
  // Proposed as administrator first, and appointed as the bridge while that waited.
  let candidate = Script(minter)
  let before = ControllerState {
    ..state,
    pending: [Pending { proposal: ControllerAdmin(candidate), ready_at: ready }],
  }
  let after = ControllerState { ..state, admin: candidate }
  let tx = change(before, after, [], ready)
  spend(
    ActivateController(0),
    Transaction { ..tx, withdrawals: [Pair(candidate, 0)] },
  )
}

test the_administrator_does_not_become_the_bridge() fail {
  let before = ControllerState {
    ..state,
    admin: Script(new_key),
    pending: [Pending { proposal: Minter(new_key), ready_at: ready }],
  }
  let after = ControllerState { ..before, minter: Some(new_key), pending: [] }
  spend(ActivateController(1), change(before, after, [], ready))
}

// ---------------------------------------------------------------- the edges

test creates_only_for_a_possible_administrator() fail {
  let nobody = VerificationKey("short")
  create(
    creation(ControllerState { ..first_state, admin: nobody, pauser: nobody }),
  )
}

test creates_up_to_the_cap() {
  create(creation(ControllerState { ..first_state, supply: 2000 * million }))
}

test the_metadata_is_made_once_and_stays_at_the_script() {
  let tx = creation(first_state)
  expect [first, metadata, ..rest] = tx.outputs
  let with = fn(changed: Output) {
    create(Transaction { ..tx, outputs: [first, changed, ..rest] })
  }
  and {
    with(metadata),
    !with(Output { ..metadata, address: alice }),
    !with(Output { ..metadata, reference_script: Some(minter) }),
    !create(
      Transaction {
        ..tx,
        outputs: [first, metadata, metadata, ..rest],
        mint: assets.add(tx.mint, policy, names.metadata, 1),
      },
    ),
  }
}

test the_administrator_is_a_possible_account() fail {
  proposes(ControllerAdmin(VerificationKey("short")), [admin_key])
}

test the_administrator_is_new() fail {
  proposes(ControllerAdmin(VerificationKey(admin_key)), [admin_key])
}

test the_policy_is_no_administrator() fail {
  proposes(ControllerAdmin(Script(policy)), [admin_key])
}

test the_minter_is_a_possible_script() fail {
  proposes(Minter("short"), [admin_key])
}

test the_minter_is_new() fail {
  proposes(Minter(minter), [admin_key])
}

test the_administrator_is_no_minter() fail {
  let council = Script(new_key)
  let before = ControllerState { ..state, admin: council }
  let proposal = Minter(new_key)
  let after = ControllerState {
    ..before,
    pending: [Pending { proposal, ready_at: now + 1000 + 2 * day }],
  }
  let tx = change(before, after, [], now)
  spend(
    ProposeController(proposal),
    Transaction { ..tx, withdrawals: [Pair(council, 0)] },
  )
}

test a_first_bridge_can_be_proposed() {
  let unset = ControllerState { ..state, minter: None }
  let proposal = Minter(new_key)
  let after = ControllerState {
    ..unset,
    pending: [Pending { proposal, ready_at: now + 1000 + 2 * day }],
  }
  spend(ProposeController(proposal), change(unset, after, [admin_key], now))
}

test the_limit_can_reach_the_cap() {
  proposes(MaxBridgeMint(2000 * million), [admin_key])
}

test mints_up_to_the_limit() {
  let exact = ControllerState { ..state, max_bridge_mint: 1000 }
  mint_from(exact, mint_transaction(exact, 10))
}

test a_negative_mint_is_no_burn() fail {
  // Whole as a transaction, with every amount negative: only the sign stands in the way.
  let action = BridgeMint {
    transfer_id: id,
    source_chain_id: 1,
    burn_reference: bytearray.replicate(32, 0xd1),
    burn_index: 4,
    recipient: alice,
    amount: -1000,
    minimum_recipient_amount: -1000,
  }
  let (grown, redeemer) = after_mint(state)
  expect FromBridge { proofs, .. } = redeemer
  let next = ControllerState { ..grown, supply: state.supply - 1000 }
  let tx = Transaction {
    ..placeholder,
    inputs: [state_input(state)],
    outputs: [
      state_output(next),
      output(alice, xfn(-990), id),
      output(treasury, xfn(-10), id),
    ],
    mint: xfn(-1000),
  }
    |> asked(action)
  spend(FromBridge { action, proofs }, tx)
}

test the_limit_stays_above_zero() fail {
  sets(
    LowerMaxBridgeMint(0),
    ControllerState { ..state, max_bridge_mint: 0 },
    admin_key,
  )
}

test a_fee_is_not_negative() fail {
  sets(
    SetBridgeFee { fee_bps: -1, treasury: Some(treasury) },
    ControllerState { ..state, bridge_fee_bps: -1 },
    admin_key,
  )
}

test the_policy_is_no_treasury() fail {
  let own = address.from_script(policy)
  sets(
    SetBridgeFee { fee_bps: 100, treasury: Some(own) },
    ControllerState { ..state, treasury: Some(own) },
    admin_key,
  )
}

// ---------------------------------------------------------------- attempts on the token

/// A second transfer, after the one that `minting` names. It burned `burn_reference` on the other chain.
fn second_mint(
  burn_reference: ByteArray,
  proofs: List<forestry.Proof>,
) -> (ControllerRedeemer, Transaction) {
  let second = bytearray.replicate(32, 0x2d)
  let (before, _) = after_mint(state)
  let action = BridgeMint {
    transfer_id: second,
    source_chain_id: 1,
    burn_reference,
    burn_index: 4,
    recipient: alice,
    amount: 1000,
    minimum_recipient_amount: 990,
  }
  let next = ControllerState {
    ..before,
    supply: before.supply + 1000,
    minted: fixtures.minted_twice,
  }
  (
    FromBridge { action, proofs },
    Transaction {
      ..placeholder,
      inputs: [state_input(before)],
      outputs: [
        state_output(next),
        output(alice, xfn(990), second),
        output(treasury, xfn(10), second),
      ],
      mint: xfn(1000),
    }
      |> asked(action),
  )
}

test the_record_is_the_one_javascript_keeps() {
  after_mint(state).1st.minted == fixtures.minted_once
}

test another_transfer_is_minted_after_the_first() {
  let (redeemer, tx) = second_mint(
    bytearray.replicate(32, 0xd2),
    fixtures.second_proofs,
  )
  spend(redeemer, tx)
}

test one_burn_is_minted_once() fail {
  // A new transfer ID for the burn that was minted already. Its own proof is good; no proof makes the burn new.
  let (redeemer, tx) = second_mint(
    bytearray.replicate(32, 0xd1),
    fixtures.same_burn_proofs,
  )
  spend(redeemer, tx)
}

test a_proof_for_another_record_is_worth_nothing() fail {
  // The proofs of the second transfer, used on the record before the first.
  let (redeemer, tx) = second_mint(
    bytearray.replicate(32, 0xd2),
    fixtures.second_proofs,
  )
  spend(redeemer, Transaction { ..tx, inputs: [state_input(state)] })
}

test a_burn_elsewhere_is_named_by_32_bytes() fail {
  let (redeemer, tx) = second_mint(
    bytearray.replicate(31, 0xd2),
    fixtures.second_proofs,
  )
  spend(redeemer, tx)
}

test another_script_does_not_ask_for_the_bridge() fail {
  let authorization: Data = Authorization { action: minting, witness: 0 }
  let request: Pairs<transaction.ScriptPurpose, Data> = [
    Pair(Withdraw(Script(new_key)), authorization),
  ]
  mint_from(
    state,
    Transaction { ..mint_transaction(state, 10), redeemers: request },
  )
}

test the_bridge_asks_by_a_withdrawal_and_in_no_other_way() fail {
  let authorization: Data = Authorization { action: minting, witness: 0 }
  let request: Pairs<transaction.ScriptPurpose, Data> = [
    Pair(transaction.Mint(minter), authorization),
  ]
  mint_from(
    state,
    Transaction { ..mint_transaction(state, 10), redeemers: request },
  )
}

test nothing_else_is_minted_along_with_a_bridge_mint() {
  let tx = mint_transaction(state, 10)
  let also = fn(name: ByteArray, quantity: Int) {
    mint_from(
      state,
      Transaction { ..tx, mint: assets.add(tx.mint, policy, name, quantity) },
    )
  }
  and {
    !also(names.metadata, 1),
    !also(names.metadata, -1),
    !also(names.controller, -1),
    !also("other", 1),
  }
}

test governance_mints_and_burns_nothing_at_all() {
  let tx = pausing()
  let with = fn(name: ByteArray, quantity: Int) {
    spend(
      Pause,
      Transaction { ..tx, mint: assets.from_asset(policy, name, quantity) },
    )
  }
  and {
    spend(Pause, tx),
    !with(names.xfn, -1),
    !with(names.metadata, 1),
    !with(names.metadata, -1),
    !with(names.controller, 1),
    !with(names.controller, -1),
  }
}

test holders_burn_only_xfn() {
  let burn = fn(name: ByteArray) {
    controller.controller.mint(
      seed,
      "",
      HolderBurn,
      policy,
      Transaction { ..placeholder, mint: assets.from_asset(policy, name, -1) },
    )
  }
  and {
    burn(names.xfn),
    !burn(names.metadata),
    !burn(names.controller),
  }
}

test an_action_changes_only_what_it_says() {
  let tx = pausing()
  let leaving = fn(next: ControllerState) {
    spend(Pause, Transaction { ..tx, outputs: [state_output(next)] })
  }
  let thief = VerificationKey(new_key)
  and {
    leaving(paused),
    !leaving(ControllerState { ..paused, admin: thief }),
    !leaving(ControllerState { ..paused, pauser: thief }),
    !leaving(ControllerState { ..paused, supply: paused.supply - 1 }),
    !leaving(ControllerState { ..paused, minter: Some(new_key) }),
    !leaving(ControllerState { ..paused, minter: None }),
    !leaving(ControllerState { ..paused, max_bridge_mint: 2 * million }),
    !leaving(ControllerState { ..paused, bridge_fee_bps: 0 }),
    !leaving(ControllerState { ..paused, treasury: Some(alice) }),
    !leaving(ControllerState { ..paused, minted: bytearray.replicate(32, 9) }),
    !leaving(
      ControllerState {
        ..paused,
        pending: [Pending { proposal: Minter(new_key), ready_at: 0 }],
      },
    ),
  }
}

test the_state_stays_where_it_is_and_as_it_is() {
  let tx = pausing()
  let good = state_output(paused)
  let leaving = fn(output: Output) {
    spend(Pause, Transaction { ..tx, outputs: [output] })
  }
  let staked = Address {
    payment_credential: Script(policy),
    stake_credential: Some(address.Inline(VerificationKey(new_key))),
  }
  and {
    leaving(good),
    // More ada is welcome.
    leaving(Output { ..good, value: assets.add(good.value, "", "", 1) }),
    !leaving(Output { ..good, address: alice }),
    // Whoever staked it would earn its rewards and vote with it.
    !leaving(Output { ..good, address: staked }),
    !leaving(Output { ..good, reference_script: Some(minter) }),
    !leaving(
      Output { ..good, value: assets.add(good.value, minter, "junk", 1) },
    ),
    !leaving(
      Output { ..good, value: assets.add(good.value, policy, names.xfn, 1) },
    ),
    !leaving(Output { ..good, value: assets.add(good.value, "", "", -1) }),
    // A datum that is only named by its hash could not be read by the next transaction.
    !leaving(Output { ..good, datum: DatumHash(bytearray.replicate(32, 7)) }),
    !leaving(Output { ..good, datum: NoDatum }),
  }
}

test proposing_needs_a_time() fail {
  // Without an end, the two days could not be counted from anywhere.
  let proposal = Minter(new_key)
  let tx = change(state, waiting(proposal), [admin_key], now)
  spend(
    ProposeController(proposal),
    Transaction { ..tx, validity_range: interval.after(now) },
  )
}

test recovering_needs_the_real_state() fail {
  // A state of the thief's own making, without the token that marks the real one.
  let forged = Output {
    ..state_output(ControllerState { ..state, admin: VerificationKey(new_key) }),
    value: assets.from_lovelace(5_000_000),
  }
  let lost = Output {
    address: address.from_script(policy),
    value: xfn(5),
    datum: NoDatum,
    reference_script: None,
  }
  let tx = Transaction {
    ..placeholder,
    inputs: [Input { output_reference: seed, output: lost }],
    reference_inputs: [
      Input { output_reference: state_reference, output: forged },
    ],
    extra_signatories: [new_key],
  }
  controller.controller.spend(seed, "", None, RecoverFromController, seed, tx)
}

// ---------------------------------------------------------------- what stays, and what changes nothing

test a_published_script_stays() {
  // Transactions refer to it. A mint for the bridge does not fit in a transaction that carries both scripts.
  let published = Output {
    address: address.from_script(policy),
    value: assets.from_lovelace(40_000_000),
    datum: NoDatum,
    reference_script: Some(minter),
  }
  let tx = Transaction {
    ..placeholder,
    inputs: [Input { output_reference: seed, output: published }],
    reference_inputs: [state_input(state)],
    extra_signatories: [admin_key],
  }
  let recover = fn(tx: Transaction) {
    controller.controller.spend(seed, "", None, RecoverFromController, seed, tx)
  }
  let plain = Output { ..published, reference_script: None }
  and {
    !recover(tx),
    recover(
      Transaction {
        ..tx,
        inputs: [Input { output_reference: seed, output: plain }],
      },
    ),
  }
}

test the_metadata_holds_only_its_token_and_a_datum_to_read() {
  let tx = creation(first_state)
  expect [first, metadata, ..rest] = tx.outputs
  let with = fn(changed: Output) {
    create(Transaction { ..tx, outputs: [first, changed, ..rest] })
  }
  and {
    with(metadata),
    with(Output { ..metadata, value: assets.add(metadata.value, "", "", 5) }),
    !with(Output { ..metadata, value: assets.merge(metadata.value, xfn(1)) }),
    !with(
      Output {
        ..metadata,
        value: assets.add(metadata.value, minter, "junk", 1),
      },
    ),
    !with(Output { ..metadata, datum: NoDatum }),
    !with(Output { ..metadata, datum: DatumHash(bytearray.replicate(32, 7)) }),
    // Only the version of the form that says it directly.
    !with(Output { ..metadata, datum: InlineDatum(metadata_datum(2)) }),
    !with(Output { ..metadata, datum: InlineDatum(metadata_datum(0)) }),
  }
}

test the_metadata_is_in_the_form_of_cip_68() fail {
  let tx = creation(first_state)
  expect [first, metadata, ..rest] = tx.outputs
  let said: Data = "FortisNet"
  create(
    Transaction {
      ..tx,
      outputs: [first, Output { ..metadata, datum: InlineDatum(said) }, ..rest],
    },
  )
}

const others_waiting =
  Pending { proposal: MaxBridgeMint(2 * million), ready_at: 7 }

test clearing_the_minter_drops_the_bridge_that_waits() {
  let before = ControllerState {
    ..state,
    pending: [
      Pending { proposal: Minter(new_key), ready_at: ready },
      others_waiting,
    ],
  }
  let clears = fn(pending) {
    spend(
      ClearMinter,
      change(
        before,
        ControllerState { ..before, minter: None, pending },
        [admin_key],
        now,
      ),
    )
  }
  and {
    clears([others_waiting]),
    // Left waiting, anyone could carry it out and undo the stop.
    !clears(before.pending),
    !clears([]),
  }
}

test the_policy_is_no_pauser() fail {
  let own = Script(policy)
  sets(SetPauser(own), ControllerState { ..state, pauser: own }, admin_key)
}

test the_bridge_is_no_pauser() fail {
  let bridge = Script(minter)
  sets(
    SetPauser(bridge),
    ControllerState { ..state, pauser: bridge },
    admin_key,
  )
}

test the_pauser_is_not_proposed_as_the_bridge() fail {
  let before = ControllerState { ..state, pauser: Script(new_key) }
  let proposal = Minter(new_key)
  let after = ControllerState {
    ..before,
    pending: [Pending { proposal, ready_at: now + 1000 + 2 * day }],
  }
  spend(ProposeController(proposal), change(before, after, [admin_key], now))
}

test the_pauser_does_not_become_the_bridge() fail {
  // Made pauser while it waited to be appointed.
  let before = ControllerState {
    ..state,
    pauser: Script(new_key),
    pending: [Pending { proposal: Minter(new_key), ready_at: ready }],
  }
  let after = ControllerState { ..before, minter: Some(new_key), pending: [] }
  spend(ActivateController(1), change(before, after, [], ready))
}

test pausing_what_is_paused_changes_nothing() fail {
  spend(Pause, change(paused, paused, [pauser_key], now))
}

test unpausing_what_is_not_paused_changes_nothing() fail {
  sets(Unpause, state, admin_key)
}

test the_same_pauser_changes_nothing() fail {
  sets(SetPauser(state.pauser), state, admin_key)
}

test the_same_fee_changes_nothing() fail {
  sets(
    SetBridgeFee { fee_bps: state.bridge_fee_bps, treasury: state.treasury },
    state,
    admin_key,
  )
}

test either_part_of_the_fee_can_change_alone() {
  and {
    sets(
      SetBridgeFee { fee_bps: 50, treasury: state.treasury },
      ControllerState { ..state, bridge_fee_bps: 50 },
      admin_key,
    ),
    sets(
      SetBridgeFee { fee_bps: state.bridge_fee_bps, treasury: Some(alice) },
      ControllerState { ..state, treasury: Some(alice) },
      admin_key,
    ),
  }
}

const week = 7 * day

test anyone_clears_away_a_proposal_whose_window_is_over() {
  let before = waiting(Minter(new_key))
  spend(CancelController(1), change(before, state, [], ready + week + 1))
}

test nobody_else_cancels_a_proposal_that_can_still_be_carried_out() fail {
  let before = waiting(Minter(new_key))
  spend(CancelController(1), change(before, state, [], ready + week))
}

test a_stranger_clears_away_only_what_is_there() fail {
  let before = waiting(Minter(new_key))
  spend(CancelController(2), change(before, before, [], ready + week + 1))
}

// ---------------------------------------------------------------- announcing

test the_administrator_announces_and_nothing_changes() {
  let tx = change(state, state, [admin_key], now)
  let leaving = fn(next: ControllerState) {
    spend(Announce, Transaction { ..tx, outputs: [state_output(next)] })
  }
  and {
    spend(Announce, tx),
    !leaving(paused),
    !leaving(ControllerState { ..state, admin: VerificationKey(new_key) }),
    !leaving(ControllerState { ..state, minter: None }),
    !leaving(ControllerState { ..state, supply: state.supply + 1 }),
    !spend(Announce, Transaction { ..tx, mint: xfn(1) }),
    !spend(Announce, Transaction { ..tx, mint: xfn(-1) }),
  }
}

test a_script_announces_by_taking_part() {
  let multisig: Credential = Script(bytearray.replicate(28, 0x33))
  let own = ControllerState { ..state, admin: multisig }
  let tx = change(own, own, [], now)
  spend(Announce, Transaction { ..tx, withdrawals: [Pair(multisig, 0)] })
}

test the_pauser_announces_nothing() fail {
  spend(Announce, change(state, state, [pauser_key], now))
}

test a_stranger_announces_nothing() fail {
  spend(Announce, change(state, state, [new_key], now))
}
