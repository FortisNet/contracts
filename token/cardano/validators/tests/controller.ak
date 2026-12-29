//// Runs the controller on whole transactions: each valid one, and the same with one thing wrong.

use aiken/crypto.{ScriptHash}
use aiken/interval
use aiken/merkle_patricia_forestry as forestry
use aiken/primitive/bytearray
use cardano/address.{Address, Credential, Script, VerificationKey}
use cardano/assets.{Assets}
use cardano/transaction.{
  InlineDatum, Input, NoDatum, Output, OutputReference, Transaction, Withdraw,
  placeholder,
}
use controller
use xfn/names
use xfn/types.{
  ActivateController, Authorization, BridgeAction, BridgeBurn, BridgeMint,
  ByController, CancelController, ClearMinter, ControllerAdmin,
  ControllerProposal, ControllerRedeemer, ControllerState, CreateToken,
  FromBridge, HolderBurn, LowerMaxBridgeMint, MaxBridgeMint, Minter, Pause,
  Pending, ProposeController, RecoverFromController, SetBridgeFee, SetPauser,
  Unpause,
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
  controller.controller.spend(seed, None, redeemer, state_reference, tx)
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
        "metadata",
      ),
      output(alice, xfn(first.supply), 0),
    ],
    mint: xfn(first.supply)
      |> assets.add(policy, names.metadata, 1)
      |> assets.add(policy, names.controller, 1),
  }
}

fn create(tx: Transaction) -> Bool {
  controller.controller.mint(seed, CreateToken, policy, tx)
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
    !create(creation(ControllerState { ..first_state, admin: Script(policy) })),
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
  controller.controller.mint(seed, HolderBurn, policy, tx)
}

test holders_cannot_mint() {
  let mint = fn(value) {
    controller.controller.mint(
      seed,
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
    !controller.controller.mint(seed, ByController, policy, tx),
    !controller.controller.mint(seed, ByController, policy, shown),
    controller.controller.mint(
      seed,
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
  spend(
    CancelController(2),
    change(waiting(Minter(new_key)), state, [pauser_key], now),
  )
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
    sets(Unpause, state, admin_key),
  }
}

test the_pauser_does_not_unpause() fail {
  sets(Unpause, state, pauser_key)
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
  let before = ControllerState { ..state, admin: multisig }
  let tx = change(before, before, [], now)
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
  let before = ControllerState { ..state, admin: multisig }
  // Its hash among the signers, or its output merely shown, proves nothing.
  let tx = change(before, before, [bytearray.replicate(28, 0x33)], now)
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
  controller.controller.spend(seed, None, RecoverFromController, seed, tx)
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
