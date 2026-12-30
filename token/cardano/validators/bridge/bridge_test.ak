//// Runs the bridge on whole transactions: each valid one, and the same with one thing wrong.

use aiken/collection/list
use aiken/crypto.{ScriptHash}
use aiken/interval
use aiken/primitive/bytearray
use bridge/bridge
use cardano/address.{
  Address, Credential, Inline, Script, VerificationKey, from_script,
}
use cardano/assets.{Assets}
use cardano/certificate.{RegisterCredential, UnregisterCredential}
use cardano/transaction.{
  InlineDatum, Input, NoDatum, Output, OutputReference, Spend, Transaction,
  Withdraw, placeholder,
}
use xfn/bridge/fixtures
use xfn/bridge/names as bridge_names
use xfn/bridge/protocol.{Certificate, Receipt, Transfer, Validators}
use xfn/bridge/types.{
  ActivateBridge, Arriving, BridgeAdmin, BridgeProposal, BridgeRedeemer,
  BridgeState, BurnWitness, ByWithdrawal, CancelBridge, CancelRegistration,
  Close, CloseBridge, Counterpart, CreateBridge, Deposit, InheritedMintWitness,
  Leaving, Lock, MarkProcessing, MintWitness, NewCounterpart, NewValidators,
  Predecessor, ProposeBridge, RecoverFromBridge, Refund, Register, Registration,
  ReopenBridge, SetGuardian, State, Witness,
}
use xfn/token/names
use xfn/token/party
use xfn/token/types.{
  Authorization, BridgeAction, BridgeBurn, BridgeMint, FromBridge, Pause,
  Pending,
} as token_types

const policy: ScriptHash = bytearray.replicate(28, 0xb0)

const token: ScriptHash = bytearray.replicate(28, 0xc0)

const local = party.cardano_mainnet

const remote = 1

const admin_key = bytearray.replicate(28, 0xad)

const guardian_key = bytearray.replicate(28, 0x9a)

const new_key = bytearray.replicate(28, 0x11)

const stake = Some(Inline(VerificationKey(bytearray.replicate(28, 0x57))))

const alice =
  Address {
    payment_credential: VerificationKey(bytearray.replicate(28, 0xa1)),
    stake_credential: stake,
  }

const bob =
  Address {
    payment_credential: VerificationKey(bytearray.replicate(28, 0xb2)),
    stake_credential: stake,
  }

const relayer = address.from_verification_key(bytearray.replicate(28, 0x4e))

const spent =
  OutputReference {
    transaction_id: bytearray.replicate(32, 0xee),
    output_index: 3,
  }

const own_reference =
  OutputReference {
    transaction_id: bytearray.replicate(32, 0xe),
    output_index: 0,
  }

const other_reference =
  OutputReference {
    transaction_id: bytearray.replicate(32, 0xf),
    output_index: 0,
  }

const validators =
  Validators {
    group_a: fixtures.group_a,
    group_b: fixtures.group_b,
    quorum_a: 2,
    quorum_b: 2,
  }

const counterpart =
  Counterpart {
    bridge: fixtures.outgoing.destination_bridge,
    token: fixtures.outgoing.destination_token,
    chain_type: protocol.evm,
  }

const state =
  BridgeState {
    admin: VerificationKey(admin_key),
    guardian: VerificationKey(guardian_key),
    validators,
    epoch: 1,
    counterpart: Some(counterpart),
    closed: False,
    pending: [],
  }

fn output(address: Address, value: Assets, datum: Data) -> Output {
  Output { address, value, datum: InlineDatum(datum), reference_script: None }
}

fn ada(lovelace: Int) -> Assets {
  assets.from_lovelace(lovelace)
}

fn state_output(state: BridgeState) -> Output {
  output(
    from_script(policy),
    ada(5_000_000) |> assets.add(policy, bridge_names.bridge, 1),
    State(state),
  )
}

/// The bridge that the one under test replaced.
const replaced =
  Some(
    Predecessor {
      bridge: fixtures.predecessor_party,
      counterpart: fixtures.predecessor_counterpart,
    },
  )

fn state_input(state: BridgeState) -> Input {
  Input { output_reference: other_reference, output: state_output(state) }
}

fn mint(redeemer, tx: Transaction) -> Bool {
  bridge.bridge.mint(
    spent,
    token,
    local,
    remote,
    replaced,
    redeemer,
    policy,
    tx,
  )
}

fn spend(redeemer: BridgeRedeemer, tx: Transaction) -> Bool {
  bridge.bridge.spend(
    spent,
    token,
    local,
    remote,
    replaced,
    None,
    redeemer,
    own_reference,
    tx,
  )
}

/// A transaction valid from `from` to `to`, in seconds.
fn between(tx: Transaction, from: Int, to: Int) -> Transaction {
  Transaction {
    ..tx,
    validity_range: interval.between(from * 1000, to * 1000 - 1),
  }
}

// ---------------------------------------------------------------- creation

const first_state =
  BridgeState {
    ..state,
    guardian: VerificationKey(admin_key),
    counterpart: None,
  }

fn creation(first: BridgeState) -> Transaction {
  Transaction {
    ..placeholder,
    inputs: [
      Input { output_reference: spent, output: output(alice, ada(1), 0) },
    ],
    outputs: [state_output(first)],
    mint: assets.from_asset(policy, bridge_names.bridge, 1),
  }
}

test creates_the_bridge() {
  mint(CreateBridge, creation(first_state))
}

test creates_only_a_clean_bridge() {
  let tx = creation(first_state)
  and {
    !mint(CreateBridge, Transaction { ..tx, inputs: [] }),
    !mint(CreateBridge, creation(BridgeState { ..first_state, epoch: 2 })),
    !mint(
      CreateBridge,
      creation(BridgeState { ..first_state, counterpart: Some(counterpart) }),
    ),
    !mint(CreateBridge, creation(BridgeState { ..first_state, closed: True })),
    !mint(
      CreateBridge,
      creation(
        BridgeState {
          ..first_state,
          validators: Validators { ..validators, quorum_a: 0 },
        },
      ),
    ),
    !mint(
      CreateBridge,
      Transaction {
        ..tx,
        mint: assets.add(tx.mint, policy, fixtures.incoming_id, 1),
      },
    ),
  }
}

// ---------------------------------------------------------------- lock

const deposit =
  Deposit {
    transfer: fixtures.outgoing,
    depositor: alice,
    registry_receipt_hash: None,
  }

fn deposit_output(d: Deposit) -> Output {
  output(
    from_script(policy),
    ada(2_000_000)
      |> assets.add(policy, protocol.transfer_id(d.transfer), 1)
      |> assets.add(token, names.xfn, d.transfer.amount),
    Leaving(d),
  )
}

fn locking(d: Deposit) -> Transaction {
  Transaction {
    ..placeholder,
    inputs: [
      Input { output_reference: spent, output: output(alice, ada(1), 0) },
    ],
    reference_inputs: [state_input(state)],
    outputs: [deposit_output(d)],
    mint: assets.from_asset(policy, protocol.transfer_id(d.transfer), 1),
  }
    |> between(1000, 2000)
}

fn locks(d: Deposit) -> Bool {
  mint(Lock { spent }, locking(d))
}

fn locks_transfer(transfer: Transfer) -> Bool {
  locks(Deposit { ..deposit, transfer })
}

test a_sound_transfer_is_locked() {
  locks(deposit)
}

test locks_only_sound_transfers() {
  let t = fixtures.outgoing
  let other = bytearray.replicate(32, 9)
  let zero = bytearray.replicate(32, 0)
  and {
    !locks_transfer(Transfer { ..t, source_chain_id: 5 }),
    !locks_transfer(Transfer { ..t, source_bridge: other }),
    !locks_transfer(Transfer { ..t, source_token: other }),
    !locks_transfer(Transfer { ..t, destination_chain_id: 5 }),
    !locks_transfer(Transfer { ..t, destination_bridge: other }),
    !locks_transfer(Transfer { ..t, destination_token: other }),
    !locks_transfer(Transfer { ..t, nonce: 5 }),
    !locks_transfer(Transfer { ..t, depositor: other }),
    !locks_transfer(Transfer { ..t, recipient: other }),
    !locks_transfer(Transfer { ..t, recipient: counterpart.bridge }),
    !locks_transfer(Transfer { ..t, recipient: counterpart.token }),
    !locks_transfer(Transfer { ..t, amount: 0, minimum_recipient_amount: 0 }),
    !locks_transfer(Transfer { ..t, amount: 2_000_000_000_000_001 }),
    !locks_transfer(Transfer { ..t, minimum_recipient_amount: t.amount + 1 }),
    !locks_transfer(Transfer { ..t, hashlock: zero }),
    !locks_transfer(Transfer { ..t, refund_after: 1999 }),
    !locks_transfer(Transfer { ..t, burn_before: 2000 }),
  }
}

test locks_only_as_new() {
  !locks(Deposit { ..deposit, registry_receipt_hash: Some(#"00") })
}

test locks_for_the_named_depositor() {
  !locks(Deposit { ..deposit, depositor: bob })
}

test locks_the_whole_amount() {
  let tx = locking(deposit)
  let good = deposit_output(deposit)
  let with = fn(output) {
    mint(Lock { spent }, Transaction { ..tx, outputs: [output] })
  }
  and {
    with(good),
    !with(
      Output { ..good, value: assets.add(good.value, token, names.xfn, -1) },
    ),
    !with(Output { ..good, value: assets.add(good.value, token, "junk", 1) }),
    !with(Output { ..good, address: alice }),
    !with(Output { ..good, reference_script: Some(token) }),
  }
}

test locks_with_its_own_nonce() {
  let tx = locking(deposit)
  and {
    // An output that is not spent, or another one that is.
    !mint(Lock { spent }, Transaction { ..tx, inputs: [] }),
    !mint(
      Lock { spent: own_reference },
      Transaction {
        ..tx,
        inputs: [
          Input {
            output_reference: own_reference,
            output: output(alice, ada(1), 0),
          },
        ],
      },
    ),
  }
}

test locks_one_at_a_time() fail {
  let tx = locking(deposit)
  mint(
    Lock { spent },
    Transaction {
      ..tx,
      mint: assets.add(tx.mint, policy, bytearray.replicate(32, 1), 1),
    },
  )
}

test locks_one_token() fail {
  let tx = locking(deposit)
  mint(
    Lock { spent },
    Transaction { ..tx, mint: assets.merge(tx.mint, tx.mint) },
  )
}

test locks_nothing_before_pairing() fail {
  let unpaired = BridgeState { ..state, counterpart: None }
  mint(
    Lock { spent },
    Transaction {
      ..locking(deposit),
      reference_inputs: [state_input(unpaired)],
    },
  )
}

test only_the_marked_state_counts() fail {
  let forged = state_input(state)
  mint(
    Lock { spent },
    Transaction {
      ..locking(deposit),
      reference_inputs: [
        Input {
          ..forged,
          output: Output { ..forged.output, value: ada(5_000_000) },
        },
      ],
    },
  )
}

test locking_needs_a_time() fail {
  mint(
    Lock { spent },
    Transaction {
      ..locking(deposit),
      validity_range: interval.after(1_000_000),
    },
  )
}

// ---------------------------------------------------------------- register

const registration =
  Registration {
    transfer: fixtures.incoming,
    recipient: bob,
    lock_receipt: fixtures.receipt,
    registered_by: relayer,
  }

fn registration_output(r: Registration) -> Output {
  output(
    from_script(policy),
    ada(2_000_000) |> assets.add(policy, protocol.transfer_id(r.transfer), 1),
    Arriving(r),
  )
}

fn registering(r: Registration) -> Transaction {
  Transaction {
    ..placeholder,
    reference_inputs: [state_input(state)],
    outputs: [registration_output(r)],
    mint: assets.from_asset(policy, protocol.transfer_id(r.transfer), 1),
  }
    |> between(1000, 2000)
}

fn registers(r: Registration) -> Bool {
  mint(Register { certificate: fixtures.lock_finalized }, registering(r))
}

fn registers_transfer(transfer: Transfer) -> Bool {
  registers(Registration { ..registration, transfer })
}

test an_attested_transfer_is_registered() {
  registers(registration)
}

test registers_only_for_this_route() {
  let t = fixtures.incoming
  let other = bytearray.replicate(32, 9)
  and {
    !registers_transfer(Transfer { ..t, source_chain_id: 2 }),
    !registers_transfer(Transfer { ..t, source_bridge: other }),
    !registers_transfer(Transfer { ..t, source_token: other }),
    !registers_transfer(Transfer { ..t, destination_chain_id: 2 }),
    !registers_transfer(Transfer { ..t, destination_bridge: other }),
    !registers_transfer(Transfer { ..t, destination_token: other }),
    !registers_transfer(Transfer { ..t, depositor: other }),
    !registers_transfer(Transfer { ..t, recipient: other }),
    !registers_transfer(
      Transfer { ..t, amount: 0, minimum_recipient_amount: 0 },
    ),
    !registers_transfer(Transfer { ..t, refund_after: 1999 }),
    !registers_transfer(Transfer { ..t, burn_before: 2000 }),
  }
}

test registers_only_what_was_attested() fail {
  registers_transfer(Transfer { ..fixtures.incoming, nonce: 8 })
}

test registers_the_attested_receipt() fail {
  registers(
    Registration {
      ..registration,
      lock_receipt: Receipt { ..fixtures.receipt, index: 5 },
    },
  )
}

test registers_the_real_recipient() {
  !registers(Registration { ..registration, recipient: alice })
}

test registers_no_script_of_ours_as_payee() {
  !registers(
    Registration { ..registration, registered_by: from_script(policy) },
  )
}

test registers_with_the_right_step() fail {
  mint(
    Register { certificate: fixtures.refund_finalized },
    registering(registration),
  )
}

test an_old_epoch_is_void() {
  !mint(
    Register { certificate: fixtures.lock_finalized },
    Transaction {
      ..registering(registration),
      reference_inputs: [state_input(BridgeState { ..state, epoch: 2 })],
    },
  )
}

test a_changed_certificate_is_void() fail {
  mint(
    Register {
      certificate: Certificate { ..fixtures.lock_finalized, valid_until: 6000 },
    },
    registering(registration),
  )
}

// ---------------------------------------------------------------- tokens

test finished_transfers_only_burn() {
  let burn = assets.from_asset(policy, fixtures.incoming_id, -1)
  and {
    mint(Close, Transaction { ..placeholder, mint: burn }),
    !mint(
      Close,
      Transaction { ..placeholder, mint: assets.add(burn, policy, "x", 1) },
    ),
  }
}

// ---------------------------------------------------------------- mark processing

const processing =
  Deposit { ..deposit, registry_receipt_hash: Some(fixtures.receipt_hash) }

fn own_input(output: Output) -> Input {
  Input { output_reference: own_reference, output }
}

fn marking(before: Deposit, after: Deposit) -> Transaction {
  Transaction {
    ..placeholder,
    inputs: [own_input(deposit_output(before))],
    reference_inputs: [state_input(state)],
    outputs: [deposit_output(after)],
  }
    |> between(1000, 2000)
}

const mark =
  MarkProcessing {
    receipt: fixtures.receipt,
    certificate: fixtures.registry_finalized,
  }

test marks() {
  spend(mark, marking(deposit, processing))
}

test marks_only_once() {
  !spend(mark, marking(processing, processing))
}

test marks_only_before_the_refund() {
  !spend(mark, marking(deposit, processing) |> between(1500, 2001))
}

test marks_and_changes_nothing_else() {
  let tx = marking(deposit, processing)
  let good = deposit_output(processing)
  let with = fn(output) { spend(mark, Transaction { ..tx, outputs: [output] }) }
  and {
    with(good),
    !with(deposit_output(deposit)),
    !with(deposit_output(Deposit { ..processing, depositor: bob })),
    !with(
      Output { ..good, value: assets.add(good.value, token, names.xfn, -1) },
    ),
    !with(Output { ..good, value: assets.add(good.value, "", "", -1) }),
    !with(Output { ..good, address: alice }),
  }
}

test marks_only_what_was_attested() fail {
  spend(
    MarkProcessing {
      receipt: Receipt { ..fixtures.receipt, index: 5 },
      certificate: fixtures.registry_finalized,
    },
    marking(
      deposit,
      Deposit {
        ..deposit,
        registry_receipt_hash: Some(
          protocol.receipt_hash(Receipt { ..fixtures.receipt, index: 5 }),
        ),
      },
    ),
  )
}

test marks_no_registration() fail {
  let tx = marking(deposit, processing)
  spend(
    mark,
    Transaction { ..tx, inputs: [own_input(registration_output(registration))] },
  )
}

// ---------------------------------------------------------------- burn

fn withdraws(action: BridgeAction, witness: Witness, tx: Transaction) -> Bool {
  withdraws_after(replaced, action, witness, tx)
}

fn withdraws_after(
  predecessor: Option<Predecessor>,
  action: BridgeAction,
  witness: Witness,
  tx: Transaction,
) -> Bool {
  bridge.bridge.withdraw(
    spent,
    token,
    local,
    remote,
    predecessor,
    Authorization { action, witness },
    Script(policy),
    tx,
  )
}

/// Adds the controller, called with `action`.
fn with_controller(tx: Transaction, action: BridgeAction) -> Transaction {
  let call: Data = FromBridge { action, proofs: [] }
  let calls: Pairs<transaction.ScriptPurpose, Data> = [Pair(Spend(spent), call)]
  Transaction {
    ..tx,
    inputs: [
      Input {
        output_reference: spent,
        output: output(
          from_script(token),
          assets.from_asset(token, names.controller, 1),
          0,
        ),
      },
      ..tx.inputs
    ],
    redeemers: calls,
  }
}

const burn_action =
  BridgeBurn {
    transfer_id: fixtures.outgoing_id,
    destination_chain_id: remote,
    amount: fixtures.outgoing.amount,
  }

const burn_witness =
  BurnWitness {
    preimage: fixtures.preimage,
    certificate: fixtures.authorize_burn,
  }

fn burning(d: Deposit) -> Transaction {
  Transaction {
    ..placeholder,
    inputs: [own_input(deposit_output(d))],
    reference_inputs: [state_input(state)],
    outputs: [output(alice, ada(2_000_000), fixtures.outgoing_id)],
    mint: assets.from_asset(policy, fixtures.outgoing_id, -1)
      |> assets.add(token, names.xfn, -fixtures.outgoing.amount),
  }
    |> between(1000, 3000)
}

test burns() {
  withdraws(
    burn_action,
    burn_witness,
    burning(processing) |> with_controller(burn_action),
  )
}

test burns_only_after_registration() fail {
  withdraws(
    burn_action,
    burn_witness,
    burning(deposit) |> with_controller(burn_action),
  )
}

test burns_only_with_the_controller() fail {
  withdraws(burn_action, burn_witness, burning(processing))
}

test burns_what_the_controller_burns() fail {
  let less = BridgeBurn {
    transfer_id: fixtures.outgoing_id,
    destination_chain_id: remote,
    amount: 1,
  }
  withdraws(
    burn_action,
    burn_witness,
    burning(processing) |> with_controller(less),
  )
}

test burns_the_whole_deposit() {
  let less = BridgeBurn {
    transfer_id: fixtures.outgoing_id,
    destination_chain_id: remote,
    amount: 1,
  }
  !withdraws(less, burn_witness, burning(processing) |> with_controller(less))
}

test a_shown_controller_does_not_count() fail {
  let tx = burning(processing) |> with_controller(burn_action)
  expect [holder, own] = tx.inputs
  withdraws(
    burn_action,
    burn_witness,
    Transaction {
      ..tx,
      inputs: [own],
      reference_inputs: [holder, ..tx.reference_inputs],
    },
  )
}

test burns_only_before_the_deadline() {
  !withdraws(
    burn_action,
    burn_witness,
    burning(processing) |> with_controller(burn_action) |> between(1000, 3001),
  )
}

test burns_only_with_the_secret() {
  let tx = burning(processing) |> with_controller(burn_action)
  let with = fn(preimage) {
    withdraws(
      burn_action,
      BurnWitness { preimage, certificate: fixtures.authorize_burn },
      tx,
    )
  }
  and {
    with(fixtures.preimage),
    !with(bytearray.replicate(32, 1)),
    !with(""),
  }
}

test burns_only_with_group_b() fail {
  withdraws(
    burn_action,
    BurnWitness {
      preimage: fixtures.preimage,
      certificate: fixtures.registry_finalized,
    },
    burning(processing) |> with_controller(burn_action),
  )
}

test the_depositor_gets_the_ada_back() {
  let tx = burning(processing) |> with_controller(burn_action)
  let with = fn(output) {
    withdraws(
      burn_action,
      burn_witness,
      Transaction { ..tx, outputs: [output] },
    )
  }
  and {
    with(output(alice, ada(2_000_000), fixtures.outgoing_id)),
    !with(output(alice, ada(1_999_999), fixtures.outgoing_id)),
    !with(output(relayer, ada(2_000_000), fixtures.outgoing_id)),
    !with(output(alice, ada(2_000_000), "")),
  }
}

test one_transfer_per_burn() fail {
  let tx = burning(processing) |> with_controller(burn_action)
  let another = Input {
    output_reference: other_reference,
    output: deposit_output(processing),
  }
  withdraws(
    burn_action,
    burn_witness,
    Transaction { ..tx, inputs: [another, ..tx.inputs] },
  )
}

test burning_ends_the_transfer() fail {
  let tx = burning(processing) |> with_controller(burn_action)
  withdraws(burn_action, burn_witness, Transaction { ..tx, mint: assets.zero })
}

test spending_by_withdrawal_needs_the_withdrawal() {
  let tx = burning(processing)
  let authorization: Data = Authorization {
    action: burn_action,
    witness: burn_witness,
  }
  let ours: Pairs<transaction.ScriptPurpose, Data> = [
    Pair(Withdraw(Script(policy)), authorization),
  ]
  let others: Pairs<transaction.ScriptPurpose, Data> = [
    Pair(Withdraw(Script(token)), authorization),
  ]
  and {
    spend(ByWithdrawal, Transaction { ..tx, redeemers: ours }),
    !spend(ByWithdrawal, Transaction { ..tx, redeemers: others }),
    !spend(ByWithdrawal, tx),
  }
}

// ---------------------------------------------------------------- refund

fn refunding(d: Deposit, from: Int) -> Transaction {
  Transaction {
    ..placeholder,
    inputs: [own_input(deposit_output(d))],
    outputs: [
      output(
        alice,
        ada(2_000_000) |> assets.add(token, names.xfn, d.transfer.amount),
        fixtures.outgoing_id,
      ),
    ],
    mint: assets.from_asset(policy, fixtures.outgoing_id, -1),
  }
    |> between(from, from + 100)
}

test refunds_after_the_deadline() {
  and {
    spend(Refund, refunding(deposit, 2000)),
    !spend(Refund, refunding(deposit, 1999)),
    spend(Refund, refunding(processing, 3000)),
    !spend(Refund, refunding(processing, 2999)),
  }
}

test refunds_the_depositor_in_full() {
  let tx = refunding(deposit, 2000)
  let xfn = fixtures.outgoing.amount
  let with = fn(to, lovelace, quantity, mark: Data) {
    let value = ada(lovelace) |> assets.add(token, names.xfn, quantity)
    spend(Refund, Transaction { ..tx, outputs: [output(to, value, mark)] })
  }
  and {
    with(alice, 2_000_000, xfn, fixtures.outgoing_id),
    !with(bob, 2_000_000, xfn, fixtures.outgoing_id),
    !with(alice, 1_999_999, xfn, fixtures.outgoing_id),
    !with(alice, 2_000_000, xfn - 1, fixtures.outgoing_id),
    !with(alice, 2_000_000, xfn, fixtures.incoming_id),
  }
}

test a_refund_ends_the_transfer() {
  let tx = refunding(deposit, 2000)
  !spend(Refund, Transaction { ..tx, mint: assets.zero })
}

test one_refund_per_transaction() fail {
  let tx = refunding(deposit, 2000)
  let another = Input {
    output_reference: other_reference,
    output: deposit_output(deposit),
  }
  spend(Refund, Transaction { ..tx, inputs: [another, ..tx.inputs] })
}

test a_deposit_without_its_token_is_none() fail {
  let good = deposit_output(deposit)
  let forged = Output {
    ..good,
    value: assets.add(good.value, policy, fixtures.outgoing_id, -1),
  }
  spend(
    Refund,
    Transaction { ..refunding(deposit, 2000), inputs: [own_input(forged)] },
  )
}

// ---------------------------------------------------------------- mint

const mint_action =
  BridgeMint {
    transfer_id: fixtures.incoming_id,
    source_chain_id: remote,
    burn_reference: fixtures.receipt.transaction_reference,
    burn_index: 4,
    recipient: bob,
    amount: fixtures.incoming.amount,
    minimum_recipient_amount: fixtures.incoming.minimum_recipient_amount,
  }

const mint_witness =
  MintWitness {
    receipt: fixtures.receipt,
    supply_after_burn: 77,
    certificate: fixtures.burn_finalized,
  }

fn minting() -> Transaction {
  Transaction {
    ..placeholder,
    inputs: [own_input(registration_output(registration))],
    reference_inputs: [state_input(state)],
    outputs: [
      output(
        bob,
        ada(2_000_000)
          |> assets.add(token, names.xfn, fixtures.incoming.amount),
        fixtures.incoming_id,
      ),
    ],
    mint: assets.from_asset(policy, fixtures.incoming_id, -1)
      |> assets.add(token, names.xfn, fixtures.incoming.amount),
  }
    |> between(4000, 5000)
}

test mints() {
  withdraws(
    mint_action,
    mint_witness,
    minting() |> with_controller(mint_action),
  )
}

// ---------------------------------------------------------------- a transfer for the bridge this one replaced

const inherited_action =
  BridgeMint {
    transfer_id: fixtures.inherited_id,
    source_chain_id: remote,
    burn_reference: fixtures.receipt.transaction_reference,
    burn_index: 4,
    recipient: bob,
    amount: fixtures.inherited.amount,
    minimum_recipient_amount: fixtures.inherited.minimum_recipient_amount,
  }

/// The same with one thing changed.
fn inherited_mint(
  source_chain_id: Int,
  burn_index: Int,
  recipient: Address,
  amount: Int,
  minimum_recipient_amount: Int,
) -> BridgeAction {
  BridgeMint {
    transfer_id: fixtures.inherited_id,
    source_chain_id,
    burn_reference: fixtures.receipt.transaction_reference,
    burn_index,
    recipient,
    amount,
    minimum_recipient_amount,
  }
}

fn inherited_witness(transfer: Transfer) -> Witness {
  InheritedMintWitness {
    transfer,
    recipient: bob,
    receipt: fixtures.receipt,
    supply_after_burn: 77,
    certificate: fixtures.inherited_burn_finalized,
  }
}

/// Nothing of the bridge is spent: the transfer was never registered here.
fn inheriting() -> Transaction {
  Transaction {
    ..placeholder,
    reference_inputs: [state_input(state)],
    outputs: [
      output(
        bob,
        ada(2_000_000)
          |> assets.add(token, names.xfn, fixtures.inherited.amount),
        fixtures.inherited_id,
      ),
    ],
    mint: assets.from_asset(token, names.xfn, fixtures.inherited.amount),
  }
    |> between(4000, 5000)
    |> with_controller(inherited_action)
}

fn inherits(transfer: Transfer, tx: Transaction) -> Bool {
  withdraws(inherited_action, inherited_witness(transfer), tx)
}

test mints_what_was_burned_for_the_replaced_bridge() {
  inherits(fixtures.inherited, inheriting())
}

test inherits_only_from_the_bridge_it_replaced() {
  let t = fixtures.inherited
  let other = bytearray.replicate(32, 9)
  let min = t.minimum_recipient_amount
  let tx = inheriting()
  let with_action = fn(action) {
    withdraws(
      action,
      inherited_witness(t),
      inheriting() |> with_controller(action),
    )
  }
  and {
    // Whatever changes in the transfer changes its ID, which the action names.
    !inherits(Transfer { ..t, destination_bridge: other }, tx),
    !inherits(Transfer { ..t, destination_bridge: fixtures.bridge_party }, tx),
    !inherits(Transfer { ..t, source_bridge: other }, tx),
    !inherits(Transfer { ..t, source_bridge: counterpart.bridge }, tx),
    !inherits(Transfer { ..t, source_token: other }, tx),
    !inherits(Transfer { ..t, source_chain_id: 2 }, tx),
    !inherits(Transfer { ..t, destination_chain_id: 2 }, tx),
    !inherits(Transfer { ..t, destination_token: other }, tx),
    !inherits(Transfer { ..t, recipient: other }, tx),
    !inherits(Transfer { ..t, amount: t.amount + 1 }, tx),
    with_action(inherited_mint(remote, 4, bob, t.amount, min)),
    !with_action(inherited_mint(2, 4, bob, t.amount, min)),
    !with_action(inherited_mint(remote, 5, bob, t.amount, min)),
    !with_action(inherited_mint(remote, 4, alice, t.amount, min)),
    !with_action(inherited_mint(remote, 4, bob, t.amount + 1, min)),
    !with_action(inherited_mint(remote, 4, bob, t.amount, 0)),
  }
}

/// Both validator groups attest these too, so only the bridge's own check of the route stands in their way.
test inherits_nothing_of_another_route() {
  list.all(
    fixtures.strays,
    fn(stray) {
      let (transfer, id, certificate) = stray
      let action = BridgeMint {
        transfer_id: id,
        source_chain_id: transfer.source_chain_id,
        burn_reference: fixtures.receipt.transaction_reference,
        burn_index: 4,
        recipient: bob,
        amount: transfer.amount,
        minimum_recipient_amount: transfer.minimum_recipient_amount,
      }
      !withdraws(
        action,
        InheritedMintWitness {
          transfer,
          recipient: bob,
          receipt: fixtures.receipt,
          supply_after_burn: 77,
          certificate,
        },
        inheriting() |> with_controller(action),
      )
    },
  )
}

test inheriting_spends_nothing_of_the_bridge() {
  let tx = inheriting()
  let with_input = fn(held: Output) {
    inherits(
      fixtures.inherited,
      Transaction { ..tx, inputs: [own_input(held), ..tx.inputs] },
    )
  }
  and {
    !with_input(registration_output(registration)),
    !with_input(deposit_output(deposit)),
    !with_input(state_output(state)),
  }
}

test inheriting_mints_no_token_of_the_bridge() {
  let tx = inheriting()
  !inherits(
    fixtures.inherited,
    Transaction {
      ..tx,
      mint: assets.add(tx.mint, policy, fixtures.inherited_id, 1),
    },
  )
}

test a_first_bridge_inherits_nothing() fail {
  withdraws_after(
    None,
    inherited_action,
    inherited_witness(fixtures.inherited),
    inheriting(),
  )
}

test an_unpaired_bridge_inherits_nothing() fail {
  let tx = inheriting()
  inherits(
    fixtures.inherited,
    Transaction {
      ..tx,
      reference_inputs: [
        state_input(BridgeState { ..state, counterpart: None }),
      ],
    },
  )
}

test inherits_only_with_both_groups() fail {
  let Certificate { epoch, valid_until, signatures_a, .. } = fixtures.inherited_burn_finalized
  withdraws(
    inherited_action,
    InheritedMintWitness {
      transfer: fixtures.inherited,
      recipient: bob,
      receipt: fixtures.receipt,
      supply_after_burn: 77,
      certificate: Certificate {
        epoch,
        valid_until,
        signatures_a,
        signatures_b: ["", "", ""],
      },
    },
    inheriting(),
  )
}

test inherits_only_what_was_attested() fail {
  withdraws(
    inherited_action,
    InheritedMintWitness {
      transfer: fixtures.inherited,
      recipient: bob,
      receipt: fixtures.receipt,
      supply_after_burn: 78,
      certificate: fixtures.inherited_burn_finalized,
    },
    inheriting(),
  )
}

test the_controller_has_to_be_asked_the_same() fail {
  withdraws(
    inherited_action,
    inherited_witness(fixtures.inherited),
    inheriting() |> with_controller(mint_action),
  )
}

test an_ordinary_mint_takes_no_inherited_witness() {
  // With a registration spent, only the registration's own transfer can be minted.
  !withdraws(
    mint_action,
    InheritedMintWitness {
      transfer: fixtures.incoming,
      recipient: bob,
      receipt: fixtures.receipt,
      supply_after_burn: 77,
      certificate: fixtures.burn_finalized,
    },
    minting() |> with_controller(mint_action),
  )
}

fn changed_mint(amount: Int, recipient: Address, index: Int) -> BridgeAction {
  BridgeMint {
    transfer_id: fixtures.incoming_id,
    source_chain_id: remote,
    burn_reference: fixtures.receipt.transaction_reference,
    burn_index: index,
    recipient,
    amount,
    minimum_recipient_amount: fixtures.incoming.minimum_recipient_amount,
  }
}

test mints_exactly_the_transfer() {
  let amount = fixtures.incoming.amount
  let with = fn(action) {
    withdraws(action, mint_witness, minting() |> with_controller(action))
  }
  and {
    with(changed_mint(amount, bob, 4)),
    !with(changed_mint(amount + 1, bob, 4)),
    !with(changed_mint(amount, relayer, 4)),
    !with(changed_mint(amount, bob, 5)),
  }
}

test mints_only_with_both_groups() fail {
  withdraws(
    mint_action,
    MintWitness {
      receipt: fixtures.receipt,
      supply_after_burn: 77,
      certificate: Certificate { ..fixtures.burn_finalized, signatures_b: [] },
    },
    minting() |> with_controller(mint_action),
  )
}

test mints_only_what_was_attested() fail {
  withdraws(
    mint_action,
    MintWitness {
      receipt: fixtures.receipt,
      supply_after_burn: 78,
      certificate: fixtures.burn_finalized,
    },
    minting() |> with_controller(mint_action),
  )
}

test a_refund_certificate_mints_nothing() fail {
  withdraws(
    mint_action,
    MintWitness {
      receipt: fixtures.receipt,
      supply_after_burn: 77,
      certificate: fixtures.refund_finalized,
    },
    minting() |> with_controller(mint_action),
  )
}

test certificates_expire() {
  !withdraws(
    mint_action,
    mint_witness,
    minting() |> with_controller(mint_action) |> between(4000, 5001),
  )
}

test a_deposit_is_never_minted() fail {
  let tx = minting() |> with_controller(mint_action)
  expect [holder, _] = tx.inputs
  withdraws(
    mint_action,
    mint_witness,
    Transaction {
      ..tx,
      inputs: [holder, own_input(deposit_output(processing))],
    },
  )
}

test the_recipient_gets_the_ada() {
  let tx = minting() |> with_controller(mint_action)
  let poor = output(
    bob,
    ada(1_999_999) |> assets.add(token, names.xfn, fixtures.incoming.amount),
    fixtures.incoming_id,
  )
  !withdraws(mint_action, mint_witness, Transaction { ..tx, outputs: [poor] })
}

// ---------------------------------------------------------------- cancel registration

fn cancelling(from: Int) -> Transaction {
  Transaction {
    ..placeholder,
    inputs: [own_input(registration_output(registration))],
    reference_inputs: [state_input(state)],
    outputs: [output(relayer, ada(2_000_000), fixtures.incoming_id)],
    mint: assets.from_asset(policy, fixtures.incoming_id, -1),
  }
    |> between(from, from + 100)
}

const cancel =
  CancelRegistration {
    receipt: fixtures.receipt,
    certificate: fixtures.refund_finalized,
  }

test cancels_after_the_last_burn() {
  and {
    spend(cancel, cancelling(3000)),
    !spend(cancel, cancelling(2999)),
  }
}

test whoever_registered_gets_the_ada_back() {
  let tx = cancelling(3000)
  !spend(
    cancel,
    Transaction {
      ..tx,
      outputs: [output(alice, ada(2_000_000), fixtures.incoming_id)],
    },
  )
}

test cancels_only_with_the_right_step() fail {
  spend(
    CancelRegistration {
      receipt: fixtures.receipt,
      certificate: fixtures.burn_finalized,
    },
    cancelling(3000),
  )
}

test a_registration_is_not_refunded() fail {
  let tx = cancelling(3000)
  spend(Refund, tx)
}

// ---------------------------------------------------------------- governance

const now = 1000

const two_days = 172_800

const seven_days = 604_800

fn change(
  before: BridgeState,
  after: BridgeState,
  signers: List<ByteArray>,
  from: Int,
) -> Transaction {
  Transaction {
    ..placeholder,
    inputs: [own_input(state_output(before))],
    outputs: [state_output(after)],
    extra_signatories: signers,
  }
    |> between(from, from + 1)
}

const ready = now + 1 + two_days

fn waiting(before: BridgeState, proposal: BridgeProposal) -> BridgeState {
  BridgeState {
    ..before,
    pending: [Pending { proposal, ready_at: ready * 1000 }],
  }
}

const unpaired = BridgeState { ..state, counterpart: None }

fn proposes(proposal: BridgeProposal, signer: ByteArray) -> Bool {
  spend(
    ProposeBridge(proposal),
    change(unpaired, waiting(unpaired, proposal), [signer], now),
  )
}

const new_validators = Validators { ..validators, quorum_a: 3 }

test the_administrator_proposes() {
  and {
    proposes(BridgeAdmin(VerificationKey(new_key)), admin_key),
    proposes(NewValidators(new_validators), admin_key),
    proposes(NewCounterpart(counterpart), admin_key),
  }
}

test nobody_else_proposes() fail {
  proposes(NewValidators(new_validators), guardian_key)
}

test unsound_validators_are_refused() fail {
  proposes(NewValidators(Validators { ..validators, quorum_a: 4 }), admin_key)
}

test the_counterpart_fits_its_chain() fail {
  // Chain 1 is an EVM chain, whose accounts are not 32 bytes of anything.
  proposes(
    NewCounterpart(Counterpart { ..counterpart, chain_type: protocol.raw32 }),
    admin_key,
  )
}

test pairing_is_for_good() fail {
  let proposal = NewCounterpart(counterpart)
  spend(
    ProposeBridge(proposal),
    change(state, waiting(state, proposal), [admin_key], now),
  )
}

fn activates(
  before: BridgeState,
  proposal: BridgeProposal,
  kind: Int,
  after: BridgeState,
  signers: List<ByteArray>,
  from: Int,
) -> Bool {
  spend(
    ActivateBridge(kind),
    change(waiting(before, proposal), after, signers, from),
  )
}

test anyone_activates_when_ready() {
  let rotated = BridgeState { ..state, validators: new_validators, epoch: 2 }
  and {
    activates(unpaired, NewCounterpart(counterpart), 2, state, [], ready),
    activates(state, NewValidators(new_validators), 1, rotated, [], ready),
    activates(
      state,
      NewValidators(new_validators),
      1,
      rotated,
      [],
      ready + seven_days - 1,
    ),
  }
}

test a_rotation_starts_a_new_epoch() {
  !activates(
    state,
    NewValidators(new_validators),
    1,
    BridgeState { ..state, validators: new_validators },
    [],
    ready,
  )
}

test not_before_it_is_ready() fail {
  activates(unpaired, NewCounterpart(counterpart), 2, state, [], ready - 1)
}

test not_after_its_window() fail {
  activates(
    unpaired,
    NewCounterpart(counterpart),
    2,
    state,
    [],
    ready + seven_days,
  )
}

test a_new_administrator_signs() {
  let new = VerificationKey(new_key)
  activates(
    state,
    BridgeAdmin(new),
    0,
    BridgeState { ..state, admin: new },
    [new_key],
    ready,
  )
}

test a_new_administrator_has_to_sign() fail {
  let new = VerificationKey(new_key)
  activates(
    state,
    BridgeAdmin(new),
    0,
    BridgeState { ..state, admin: new },
    [admin_key],
    ready,
  )
}

const closed = BridgeState { ..state, closed: True }

test the_administrator_and_the_guardian_close() {
  and {
    spend(CloseBridge, change(state, closed, [admin_key], now)),
    spend(CloseBridge, change(state, closed, [guardian_key], now)),
  }
}

test a_stranger_does_not_close() fail {
  spend(CloseBridge, change(state, closed, [new_key], now))
}

test a_closed_bridge_is_not_closed_again() fail {
  spend(CloseBridge, change(closed, closed, [admin_key], now))
}

test a_closed_bridge_locks_nothing() fail {
  mint(
    Lock { spent },
    Transaction { ..locking(deposit), reference_inputs: [state_input(closed)] },
  )
}

test a_closed_bridge_registers_nothing() fail {
  mint(
    Register { certificate: fixtures.lock_finalized },
    Transaction {
      ..registering(registration),
      reference_inputs: [state_input(closed)],
    },
  )
}

test the_administrator_reopens() {
  spend(ReopenBridge, change(closed, state, [admin_key], now))
}

test the_guardian_does_not_reopen() fail {
  spend(ReopenBridge, change(closed, state, [guardian_key], now))
}

test an_open_bridge_is_not_reopened() fail {
  spend(ReopenBridge, change(state, state, [admin_key], now))
}

test the_guardian_only_cancels() {
  let before = waiting(state, NewValidators(new_validators))
  spend(CancelBridge(1), change(before, state, [guardian_key], now))
}

test the_guardian_appoints_nobody() fail {
  let new = VerificationKey(new_key)
  let after = BridgeState { ..state, guardian: new }
  spend(SetGuardian(new), change(state, after, [guardian_key], now))
}

test the_administrator_appoints_the_guardian() {
  let new = VerificationKey(new_key)
  let after = BridgeState { ..state, guardian: new }
  spend(SetGuardian(new), change(state, after, [admin_key], now))
}

test governance_changes_only_what_it_says() {
  let new = VerificationKey(new_key)
  let after = BridgeState { ..state, guardian: new }
  let tx = change(state, after, [admin_key], now)
  and {
    !spend(
      SetGuardian(new),
      Transaction {
        ..tx,
        outputs: [state_output(BridgeState { ..after, epoch: 9 })],
      },
    ),
    !spend(
      SetGuardian(new),
      Transaction {
        ..tx,
        mint: assets.from_asset(policy, fixtures.incoming_id, 1),
      },
    ),
  }
}

test a_deposit_is_no_state() fail {
  let tx = change(state, state, [admin_key], now)
  spend(
    SetGuardian(state.guardian),
    Transaction { ..tx, inputs: [own_input(deposit_output(deposit))] },
  )
}

// ---------------------------------------------------------------- recovery and account

fn recovers(value: Assets, signer: ByteArray) -> Bool {
  let lost = Output {
    address: from_script(policy),
    value,
    datum: NoDatum,
    reference_script: None,
  }
  spend(
    RecoverFromBridge,
    Transaction {
      ..placeholder,
      inputs: [own_input(lost)],
      reference_inputs: [state_input(state)],
      extra_signatories: [signer],
    },
  )
}

test recovers_only_what_was_sent_by_mistake() {
  let xfn = assets.from_asset(token, names.xfn, 5)
  and {
    recovers(xfn, admin_key),
    !recovers(xfn, guardian_key),
    !recovers(deposit_output(deposit).value, admin_key),
    !recovers(registration_output(registration).value, admin_key),
    !recovers(state_output(state).value, admin_key),
  }
}

test the_account_stays_registered() {
  let own: Credential = Script(policy)
  let publish = fn(certificate) {
    bridge.bridge.publish(
      spent,
      token,
      local,
      remote,
      replaced,
      0,
      certificate,
      placeholder,
    )
  }
  and {
    publish(RegisterCredential { credential: own, deposit: Never }),
    !publish(UnregisterCredential { credential: own, refund: Never }),
  }
}

// ---------------------------------------------------------------- malformed transactions

fn without_datum(held: Output) -> Output {
  Output { ..held, datum: NoDatum }
}

fn with_datum(held: Output, datum: Data) -> Output {
  Output { ..held, datum: InlineDatum(datum) }
}

fn locks_into(held: Output) -> Bool {
  mint(Lock { spent }, Transaction { ..locking(deposit), outputs: [held] })
}

test a_lock_opens_a_deposit() fail {
  locks_into(with_datum(deposit_output(deposit), Arriving(registration)))
}

test a_lock_has_a_datum() fail {
  locks_into(without_datum(deposit_output(deposit)))
}

test a_lock_is_well_formed() fail {
  locks_into(with_datum(deposit_output(deposit), "deposit"))
}

fn registers_into(held: Output) -> Bool {
  mint(
    Register { certificate: fixtures.lock_finalized },
    Transaction { ..registering(registration), outputs: [held] },
  )
}

test a_registration_opens_no_deposit() fail {
  registers_into(
    with_datum(registration_output(registration), Leaving(deposit)),
  )
}

test registers_nothing_before_pairing() fail {
  mint(
    Register { certificate: fixtures.lock_finalized },
    Transaction {
      ..registering(registration),
      reference_inputs: [state_input(unpaired)],
    },
  )
}

fn locks_reading(shown: Output) -> Bool {
  mint(
    Lock { spent },
    Transaction {
      ..locking(deposit),
      reference_inputs: [
        Input { output_reference: other_reference, output: shown },
      ],
    },
  )
}

test the_state_that_is_read_has_a_datum() fail {
  locks_reading(without_datum(state_output(state)))
}

test the_state_that_is_read_is_a_state() fail {
  locks_reading(with_datum(state_output(state), Leaving(deposit)))
}

fn creates_into(held: Output) -> Bool {
  mint(CreateBridge, Transaction { ..creation(first_state), outputs: [held] })
}

test creates_a_state_with_a_datum() fail {
  creates_into(without_datum(state_output(first_state)))
}

test creates_a_state_and_nothing_else() fail {
  creates_into(with_datum(state_output(first_state), Leaving(deposit)))
}

fn refunds_from(held: Output) -> Bool {
  spend(
    Refund,
    Transaction { ..refunding(deposit, 2000), inputs: [own_input(held)] },
  )
}

test a_transfer_has_a_datum() fail {
  refunds_from(without_datum(deposit_output(deposit)))
}

test a_transfer_is_well_formed() fail {
  refunds_from(with_datum(deposit_output(deposit), "deposit"))
}

test what_is_spent_is_at_the_script() fail {
  refunds_from(output(alice, ada(2_000_000), 0))
}

test what_is_spent_is_among_the_inputs() fail {
  bridge.bridge.spend(
    spent,
    token,
    local,
    remote,
    replaced,
    None,
    Refund,
    other_reference,
    refunding(deposit, 2000),
  )
}

test a_deposit_is_not_cancelled() fail {
  spend(
    cancel,
    Transaction {
      ..cancelling(3000),
      inputs: [own_input(deposit_output(deposit))],
    },
  )
}

fn governs_from(held: Output) -> Bool {
  let new = VerificationKey(new_key)
  let tx = change(
    state,
    BridgeState { ..state, guardian: new },
    [admin_key],
    now,
  )
  spend(SetGuardian(new), Transaction { ..tx, inputs: [own_input(held)] })
}

test governing_needs_a_state_with_a_datum() fail {
  governs_from(without_datum(state_output(state)))
}

test governing_needs_a_state() fail {
  governs_from(with_datum(state_output(state), Leaving(deposit)))
}

test a_stranger_does_not_cancel() fail {
  let before = waiting(state, NewValidators(new_validators))
  spend(CancelBridge(1), change(before, state, [new_key], now))
}

test a_paired_bridge_is_not_paired_again() fail {
  // Announced before the bridge was paired by another proposal: activation looks again.
  let other = Counterpart { ..counterpart, bridge: bytearray.replicate(32, 9) }
  activates(
    state,
    NewCounterpart(other),
    2,
    BridgeState { ..state, counterpart: Some(other) },
    [],
    ready,
  )
}

test the_guardian_is_a_possible_account() fail {
  let nobody = VerificationKey("short")
  spend(
    SetGuardian(nobody),
    change(state, BridgeState { ..state, guardian: nobody }, [admin_key], now),
  )
}

test only_the_script_withdraws() fail {
  bridge.bridge.withdraw(
    spent,
    token,
    local,
    remote,
    replaced,
    Authorization { action: mint_action, witness: mint_witness },
    VerificationKey(admin_key),
    minting() |> with_controller(mint_action),
  )
}

test a_registration_is_never_burned() fail {
  // Everything else is as for its mint, so only the kind of transfer stands in the way.
  withdraws(
    mint_action,
    burn_witness,
    minting() |> with_controller(mint_action),
  )
}

test a_deposit_is_never_minted_by_its_burn() fail {
  withdraws(
    burn_action,
    mint_witness,
    burning(processing) |> with_controller(burn_action),
  )
}

test the_controller_is_called() fail {
  let tx = minting() |> with_controller(mint_action)
  withdraws(mint_action, mint_witness, Transaction { ..tx, redeemers: [] })
}

test the_controller_is_called_for_the_bridge() fail {
  let tx = minting() |> with_controller(mint_action)
  let call: Data = Pause
  let calls: Pairs<transaction.ScriptPurpose, Data> = [Pair(Spend(spent), call)]
  withdraws(mint_action, mint_witness, Transaction { ..tx, redeemers: calls })
}

// ---------------------------------------------------------------- the edges

fn locks_from(depositor: Address) -> Bool {
  locks(
    Deposit {
      ..deposit,
      depositor,
      transfer: Transfer {
        ..fixtures.outgoing,
        depositor: party.party_of(depositor, local),
      },
    },
  )
}

test locks_for_anyone_but_the_scripts() {
  and {
    locks_from(bob),
    !locks_from(from_script(policy)),
    !locks_from(from_script(token)),
  }
}

const made_up = bytearray.replicate(32, 9)

test a_lock_is_named_after_its_transfer() {
  let good = deposit_output(deposit)
  let renamed = Output {
    ..good,
    value: good.value
      |> assets.add(policy, fixtures.outgoing_id, -1)
      |> assets.add(policy, made_up, 1),
  }
  !mint(
    Lock { spent },
    Transaction {
      ..locking(deposit),
      outputs: [renamed],
      mint: assets.from_asset(policy, made_up, 1),
    },
  )
}

test locks_at_the_edges_of_sound_terms() {
  let t = fixtures.outgoing
  and {
    locks_transfer(Transfer { ..t, minimum_recipient_amount: 0 }),
    locks_transfer(Transfer { ..t, minimum_recipient_amount: t.amount }),
    locks_transfer(
      Transfer {
        ..t,
        amount: 2_000_000_000_000_000,
        minimum_recipient_amount: 0,
      },
    ),
  }
}

test a_negative_minimum_is_unsound() {
  // Under a made-up name: the real one cannot be computed for a negative number.
  let t = Transfer { ..fixtures.outgoing, minimum_recipient_amount: -1 }
  let held = output(
    from_script(policy),
    ada(2_000_000)
      |> assets.add(policy, made_up, 1)
      |> assets.add(token, names.xfn, t.amount),
    Leaving(Deposit { ..deposit, transfer: t }),
  )
  !mint(
    Lock { spent },
    Transaction {
      ..locking(deposit),
      outputs: [held],
      mint: assets.from_asset(policy, made_up, 1),
    },
  )
}

test a_deadline_at_the_beginning_of_time_is_unsound() {
  // The transaction is valid before then, so only the terms refuse it.
  let t = Transfer { ..fixtures.outgoing, refund_after: 0, burn_before: 1 }
  !mint(
    Lock { spent },
    locking(Deposit { ..deposit, transfer: t }) |> between(-1, 0),
  )
}

fn registers_for(recipient: Address) -> Bool {
  registers(
    Registration {
      ..registration,
      recipient,
      transfer: Transfer {
        ..fixtures.incoming,
        recipient: party.party_of(recipient, local),
      },
    },
  )
}

test registers_no_script_of_ours_as_recipient() {
  and {
    !registers_for(from_script(policy)),
    !registers_for(from_script(token)),
  }
}

test whoever_registers_can_be_paid_back() fail {
  let nobody = Address {
    payment_credential: VerificationKey("short"),
    stake_credential: None,
  }
  registers(Registration { ..registration, registered_by: nobody })
}

test registers_at_the_bridge_and_nothing_else() {
  let good = registration_output(registration)
  and {
    registers_into(good),
    !registers_into(Output { ..good, address: alice }),
    !registers_into(
      Output { ..good, value: assets.add(good.value, token, "junk", 1) },
    ),
    !registers_into(Output { ..good, reference_script: Some(token) }),
  }
}

test a_registration_is_named_after_its_transfer() {
  let renamed = output(
    from_script(policy),
    ada(2_000_000) |> assets.add(policy, made_up, 1),
    Arriving(registration),
  )
  !mint(
    Register { certificate: fixtures.lock_finalized },
    Transaction {
      ..registering(registration),
      outputs: [renamed],
      mint: assets.from_asset(policy, made_up, 1),
    },
  )
}

test marking_mints_nothing() {
  !spend(
    mark,
    Transaction {
      ..marking(deposit, processing),
      mint: assets.from_asset(policy, "junk", 1),
    },
  )
}

test cancelling_ends_the_registration() {
  !spend(cancel, Transaction { ..cancelling(3000), mint: assets.zero })
}

test inherits_nothing_for_the_scripts() {
  let (transfer, id, certificate) = fixtures.stray_to_the_bridge
  let recipient = from_script(policy)
  let action = BridgeMint {
    transfer_id: id,
    source_chain_id: remote,
    burn_reference: fixtures.receipt.transaction_reference,
    burn_index: 4,
    recipient,
    amount: transfer.amount,
    minimum_recipient_amount: transfer.minimum_recipient_amount,
  }
  !withdraws(
    action,
    InheritedMintWitness {
      transfer,
      recipient,
      receipt: fixtures.receipt,
      supply_after_burn: 77,
      certificate,
    },
    inheriting() |> with_controller(action),
  )
}

test the_ada_goes_with_the_xfn() {
  let tx = minting() |> with_controller(mint_action)
  let paid = fn(to: Address, marked: Data) {
    let payment = output(
      to,
      ada(2_000_000)
        |> assets.add(token, names.xfn, fixtures.incoming.amount),
      marked,
    )
    withdraws(
      mint_action,
      mint_witness,
      Transaction { ..tx, outputs: [payment] },
    )
  }
  and {
    paid(bob, fixtures.incoming_id),
    !paid(alice, fixtures.incoming_id),
    !paid(bob, fixtures.outgoing_id),
  }
}

test creates_only_for_a_possible_administrator() fail {
  let nobody = VerificationKey("short")
  mint(
    CreateBridge,
    creation(BridgeState { ..first_state, admin: nobody, guardian: nobody }),
  )
}

test creates_the_state_at_the_bridge_and_nothing_else() {
  let good = state_output(first_state)
  and {
    creates_into(good),
    !creates_into(Output { ..good, address: alice }),
    !creates_into(
      Output { ..good, value: assets.add(good.value, token, "junk", 1) },
    ),
    !creates_into(Output { ..good, reference_script: Some(token) }),
  }
}

test the_counterparts_bridge_is_well_formed() fail {
  // An EVM account is 20 bytes behind 12 zero bytes.
  proposes(
    NewCounterpart(Counterpart { ..counterpart, bridge: made_up }),
    admin_key,
  )
}

test the_counterparts_token_is_well_formed() fail {
  proposes(
    NewCounterpart(Counterpart { ..counterpart, token: made_up }),
    admin_key,
  )
}

test the_first_assigned_chain_is_no_evm_chain() {
  let proposal = NewCounterpart(
    Counterpart {
      bridge: made_up,
      token: bytearray.replicate(32, 8),
      chain_type: protocol.raw32,
    },
  )
  bridge.bridge.spend(
    spent,
    token,
    local,
    protocol.first_assigned_chain_id,
    replaced,
    None,
    ProposeBridge(proposal),
    own_reference,
    change(unpaired, waiting(unpaired, proposal), [admin_key], now),
  )
}

test a_new_administrator_is_a_possible_account() fail {
  proposes(BridgeAdmin(VerificationKey("short")), admin_key)
}

test a_new_administrator_is_new() fail {
  proposes(BridgeAdmin(VerificationKey(admin_key)), admin_key)
}

test the_guardian_role_follows_an_administrator_who_held_it() {
  let new = VerificationKey(new_key)
  let own = BridgeState { ..state, guardian: state.admin }
  activates(
    own,
    BridgeAdmin(new),
    0,
    BridgeState { ..own, admin: new, guardian: new },
    [new_key],
    ready,
  )
}

test the_secret_is_32_bytes() {
  // This transfer names the hash of a shorter secret, and group B authorizes its burn.
  let t = fixtures.outgoing_short
  let id = fixtures.outgoing_short_id
  let action = BridgeBurn {
    transfer_id: id,
    destination_chain_id: remote,
    amount: t.amount,
  }
  let tx = Transaction {
    ..placeholder,
    inputs: [own_input(deposit_output(Deposit { ..processing, transfer: t }))],
    reference_inputs: [state_input(state)],
    outputs: [output(alice, ada(2_000_000), id)],
    mint: assets.from_asset(policy, id, -1)
      |> assets.add(token, names.xfn, -t.amount),
  }
    |> between(1000, 3000)
    |> with_controller(action)
  !withdraws(
    action,
    BurnWitness {
      preimage: fixtures.short_preimage,
      certificate: fixtures.authorize_burn_short,
    },
    tx,
  )
}
