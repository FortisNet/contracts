//// Moves XFN between Cardano and one paired chain: the counterpart of `InterledgerBridge` on EVM chains, with the
//// same transfer IDs, receipts, hashlock and validator certificates.
////
//// Every transfer has its own output at this script's address, marked by a token named after the transfer, so
//// transfers do not wait for one another. Two groups of validators attest what happened on the other chain. A mint
//// needs both, so one honest group is enough to stop an unbacked mint.
////
//// A bridge can replace another one. The one it replaces can no longer mint, so this one mints what was burned on
//// the other chain for it: the same transfer, attested by this bridge's validators. See `InheritedMintWitness`.
////
//// The administrator or the guardian can close the bridge to new transfers; those under way still finish.
////
//// Leaving Cardano:  `Lock`, `MarkProcessing`, then a withdrawal with `BridgeBurn`; or `Refund` after the deadline.
//// Arriving:         `Register`, then a withdrawal with `BridgeMint`; or `CancelRegistration` after a refund there.

use aiken/collection/list
use aiken/collection/pairs
use aiken/crypto.{ScriptHash}
use aiken/primitive/bytearray
use cardano/address.{Credential, Script}
use cardano/assets.{Assets, PolicyId}
use cardano/certificate.{Certificate, RegisterCredential}
use cardano/transaction.{
  InlineDatum, Input, Output, OutputReference, Spend, Transaction, Withdraw,
}
use xfn/bridge/deadline
use xfn/bridge/names as bridge_names
use xfn/bridge/protocol.{
  AuthorizeBurn, BurnFinalized, LockFinalized, RefundFinalized,
  RegistryFinalized, Stage, Transfer,
}
use xfn/bridge/types.{
  ActivateBridge, Arriving, BridgeAdmin, BridgeDatum, BridgeProposal,
  BridgeRedeemer, BridgeState, BridgeTokenRedeemer, BurnWitness, ByWithdrawal,
  CancelBridge, CancelRegistration, Close, CloseBridge, Counterpart,
  CreateBridge, Deposit, InheritedMintWitness, Leaving, Lock, MarkProcessing,
  MintWitness, NewCounterpart, NewValidators, Predecessor, ProposeBridge,
  RecoverFromBridge, Refund, Register, Registration, ReopenBridge, SetGuardian,
  State, Witness,
}
use xfn/token/names
use xfn/token/party
use xfn/token/supply.{max_supply}
use xfn/token/tx
use xfn/token/types.{
  Authorization, BridgeAction, BridgeBurn, BridgeMint, ControllerRedeemer,
  FromBridge,
} as token_types

/// `seed` makes the script unique. `controller` is the XFN policy. Both chain IDs are permanent, and so is the
/// bridge that this one replaces, if any: a bridge to the same chain.
validator bridge(
  seed: OutputReference,
  controller: ScriptHash,
  local_chain_id: Int,
  counterpart_chain_id: Int,
  predecessor: Option<Predecessor>,
) {
  mint(redeemer: BridgeTokenRedeemer, policy: PolicyId, self: Transaction) {
    when redeemer is {
      CreateBridge -> is_created(self, seed, policy)
      Lock { spent } -> {
        let (id, output, datum) = opened(self, policy)
        expect Leaving(deposit) = datum
        let Deposit { transfer: t, depositor, registry_receipt_hash } = deposit
        let state = state_of(self, policy)
        expect Some(counterpart) = state.counterpart
        and {
          !state.closed,
          list.any(self.inputs, fn(input) { input.output_reference == spent }),
          t.nonce == protocol.nonce_of(spent),
          t.source_chain_id == local_chain_id,
          t.source_bridge == protocol.script_party(policy, local_chain_id),
          t.source_token == protocol.token_party(controller, names.xfn),
          t.destination_chain_id == counterpart_chain_id,
          t.destination_bridge == counterpart.bridge,
          t.destination_token == counterpart.token,
          t.depositor == party.party_of(depositor, local_chain_id),
          // A refund to one of the scripts would be lost.
          is_outside(depositor.payment_credential, policy, controller),
          protocol.is_valid_party(t.recipient, counterpart.chain_type),
          t.recipient != counterpart.bridge,
          t.recipient != counterpart.token,
          has_sound_terms(t),
          deadline.is_before(self.validity_range, t.refund_after),
          registry_receipt_hash == None,
          tx.is_kept(
            output,
            address.from_script(policy),
            deposit_value(policy, controller, id, t.amount),
            datum,
          ),
          id == protocol.transfer_id(t),
        }
      }
      Register { certificate } -> {
        let (id, output, datum) = opened(self, policy)
        expect Arriving(registration) = datum
        let Registration { transfer: t, recipient, lock_receipt, registered_by }
          = registration
        let state = state_of(self, policy)
        expect Some(counterpart) = state.counterpart
        and {
          !state.closed,
          t.source_chain_id == counterpart_chain_id,
          t.source_bridge == counterpart.bridge,
          t.source_token == counterpart.token,
          t.destination_chain_id == local_chain_id,
          t.destination_bridge == protocol.script_party(policy, local_chain_id),
          t.destination_token == protocol.token_party(controller, names.xfn),
          protocol.is_valid_party(t.depositor, counterpart.chain_type),
          t.recipient == party.party_of(recipient, local_chain_id),
          is_outside(recipient.payment_credential, policy, controller),
          // Checked now, so that the ada can always be returned.
          party.party_of(registered_by, local_chain_id) != "",
          is_outside(registered_by.payment_credential, policy, controller),
          has_sound_terms(t),
          deadline.is_before(self.validity_range, t.refund_after),
          tx.is_kept(
            output,
            address.from_script(policy),
            assets.from_asset(policy, id, 1),
            datum,
          ),
          id == protocol.transfer_id(t),
          is_attested(
            self,
            state,
            LockFinalized,
            local_chain_id,
            policy,
            id,
            protocol.receipt_hash(lock_receipt),
            certificate,
          ),
        }
      }
      // These tokens are only ever at this script's address, and `spend` decides when they may go.
      Close ->
        list.all(tx.minted_under(self, policy), fn(token) { token.2nd < 0 })
    }
  }

  spend(
    _datum: Option<Data>,
    redeemer: BridgeRedeemer,
    own_reference: OutputReference,
    self: Transaction,
  ) {
    // One output of this script at a time, so nothing can be counted twice.
    expect [input] = own_inputs(self, own_reference)
    expect Script(policy) = input.output.address.payment_credential
    let outside_token = assets.tokens(input.output.value, policy)
    when redeemer is {
      ByWithdrawal -> pairs.has_key(self.redeemers, Withdraw(Script(policy)))
      // Something sent here by mistake: it holds none of the bridge's tokens.
      RecoverFromBridge -> and {
          outside_token == assets.tokens(assets.zero, policy),
          tx.is_authorized(self, state_of(self, policy).admin),
        }
      // Group A attests that the transfer is registered on the other chain. From here it can be refunded only after
      // `burn_before`.
      MarkProcessing { receipt, certificate } -> {
        expect (id, Leaving(deposit)) = held(input, policy)
        let evidence = protocol.receipt_hash(receipt)
        let next = Leaving(
          Deposit { ..deposit, registry_receipt_hash: Some(evidence) },
        )
        and {
          deposit.registry_receipt_hash == None,
          deadline.is_before(self.validity_range, deposit.transfer.refund_after),
          tx.mints_exactly(self, policy, []),
          tx.is_kept(
            tx.output_with(self.outputs, policy, id),
            input.output.address,
            input.output.value,
            next,
          ),
          is_attested(
            self,
            state_of(self, policy),
            RegistryFinalized,
            local_chain_id,
            policy,
            id,
            evidence,
            certificate,
          ),
        }
      }
      // By anyone: after `refund_after` if the transfer was never taken up, or after `burn_before` if it was but was
      // never burned.
      Refund -> {
        expect (id, Leaving(deposit)) = held(input, policy)
        let deadline = when deposit.registry_receipt_hash is {
          None -> deposit.transfer.refund_after
          Some(_) -> deposit.transfer.burn_before
        }
        and {
          deadline.is_from(self.validity_range, deadline),
          tx.mints_exactly(self, policy, [Pair(id, -1)]),
          tx.is_paid(
            self.outputs,
            deposit.depositor,
            id,
            assets.add(input.output.value, policy, id, -1),
          ),
        }
      }
      // Both groups attest that the transfer was refunded on the other chain.
      CancelRegistration { receipt, certificate } -> {
        expect (id, Arriving(registration)) = held(input, policy)
        and {
          // The source can burn until then, so before it a refund cannot be the final word.
          deadline.is_from(
            self.validity_range,
            registration.transfer.burn_before,
          ),
          tx.mints_exactly(self, policy, [Pair(id, -1)]),
          tx.is_paid(
            self.outputs,
            registration.registered_by,
            id,
            ada_of(input),
          ),
          is_attested(
            self,
            state_of(self, policy),
            RefundFinalized,
            local_chain_id,
            policy,
            id,
            protocol.receipt_hash(receipt),
            certificate,
          ),
        }
      }
      _ -> {
        expect
          assets.quantity_of(input.output.value, policy, bridge_names.bridge) == 1
        expect InlineDatum(datum) = input.output.datum
        expect State(state): BridgeDatum = datum
        let next = govern(self, state, redeemer, counterpart_chain_id)
        and {
          tx.mints_exactly(self, policy, []),
          tx.is_kept(
            tx.output_with(self.outputs, policy, bridge_names.bridge),
            input.output.address,
            input.output.value,
            State(next),
          ),
        }
      }
    }
  }

  /// Burns or mints together with the controller, which runs in the same transaction.
  withdraw(
    redeemer: Authorization<Witness>,
    account: Credential,
    self: Transaction,
  ) {
    expect Script(policy) = account
    let own_inputs = list.filter(
      self.inputs,
      fn(input) { input.output.address.payment_credential == account },
    )
    let state = state_of(self, policy)
    let Authorization { action, witness } = redeemer
    expect is_controller_given(self, controller, action)
    when witness is {
      InheritedMintWitness {
        transfer: t,
        recipient,
        receipt,
        supply_after_burn,
        certificate,
      } -> {
        expect Some(Predecessor { bridge: replaced, counterpart: source }) = predecessor
        expect Some(counterpart) = state.counterpart
        let id = protocol.transfer_id(t)
        and {
          // This path looks at no output of the bridge, so it must not let one be spent.
          own_inputs == [],
          tx.mints_exactly(self, policy, []),
          t.source_chain_id == counterpart_chain_id,
          t.source_bridge == source,
          t.source_token == counterpart.token,
          t.destination_chain_id == local_chain_id,
          t.destination_bridge == replaced,
          t.destination_token == protocol.token_party(controller, names.xfn),
          t.recipient == party.party_of(recipient, local_chain_id),
          is_outside(recipient.payment_credential, policy, controller),
          has_sound_terms(t),
          // The controller mints a transfer once, whichever bridge asks, and checks that the recipient is paid.
          action == BridgeMint {
            transfer_id: id,
            source_chain_id: t.source_chain_id,
            burn_reference: receipt.transaction_reference,
            burn_index: receipt.index,
            recipient,
            amount: t.amount,
            minimum_recipient_amount: t.minimum_recipient_amount,
          },
          is_attested(
            self,
            state,
            BurnFinalized,
            local_chain_id,
            policy,
            id,
            protocol.evidence_hash(receipt, supply_after_burn),
            certificate,
          ),
        }
      }
      _ -> {
        expect [input] = own_inputs
        let (id, datum) = held(input, policy)
        expect tx.mints_exactly(self, policy, [Pair(id, -1)])
        when witness is {
          // By anyone who has the sender's secret and group B's authorization.
          BurnWitness { preimage, certificate } -> {
            expect Leaving(deposit) = datum
            let t = deposit.transfer
            expect Some(evidence) = deposit.registry_receipt_hash
            and {
              action == BridgeBurn {
                transfer_id: id,
                destination_chain_id: t.destination_chain_id,
                amount: t.amount,
              },
              deadline.is_before(self.validity_range, t.burn_before),
              is_preimage(preimage, t.hashlock),
              tx.is_paid(self.outputs, deposit.depositor, id, ada_of(input)),
              is_attested(
                self,
                state,
                AuthorizeBurn,
                local_chain_id,
                policy,
                id,
                evidence,
                certificate,
              ),
            }
          }
          // By anyone, once both groups attest the burn on the other chain. There is no deadline: if it fails, for
          // example because bridge mints are paused, it can be repeated.
          MintWitness { receipt, supply_after_burn, certificate } -> {
            expect Arriving(registration) = datum
            let t = registration.transfer
            and {
              action == BridgeMint {
                transfer_id: id,
                source_chain_id: t.source_chain_id,
                burn_reference: receipt.transaction_reference,
                burn_index: receipt.index,
                recipient: registration.recipient,
                amount: t.amount,
                minimum_recipient_amount: t.minimum_recipient_amount,
              },
              // The controller checks that this output also holds the XFN.
              list.any(
                self.outputs,
                fn(output) {
                  let mark: Data = id
                  and {
                    output.address == registration.recipient,
                    output.datum == InlineDatum(mark),
                    assets.lovelace_of(output.value) >= assets.lovelace_of(
                      input.output.value,
                    ),
                  }
                },
              ),
              is_attested(
                self,
                state,
                BurnFinalized,
                local_chain_id,
                policy,
                id,
                protocol.evidence_hash(receipt, supply_after_burn),
                certificate,
              ),
            }
          }
          InheritedMintWitness { .. } -> False
        }
      }
    }
  }

  /// The script's reward account has to be registered before it can be used, and must stay registered.
  publish(_redeemer: Data, certificate: Certificate, _self: Transaction) {
    when certificate is {
      RegisterCredential { .. } -> True
      _ -> False
    }
  }

  else(_) {
    fail
  }
}

// ---------------------------------------------------------------- creation

fn is_created(
  self: Transaction,
  seed: OutputReference,
  policy: PolicyId,
) -> Bool {
  let output = tx.output_with(self.outputs, policy, bridge_names.bridge)
  expect InlineDatum(datum) = output.datum
  expect State(state): BridgeDatum = datum
  and {
    list.any(self.inputs, fn(input) { input.output_reference == seed }),
    party.is_valid_credential(state.admin),
    protocol.valid_validators(state.validators),
    state == BridgeState {
      admin: state.admin,
      guardian: state.admin,
      validators: state.validators,
      epoch: 1,
      counterpart: None,
      closed: False,
      pending: [],
    },
    tx.mints_exactly(self, policy, [Pair(bridge_names.bridge, 1)]),
    tx.is_kept(
      output,
      address.from_script(policy),
      assets.from_asset(policy, bridge_names.bridge, 1),
      datum,
    ),
  }
}

// ---------------------------------------------------------------- reading

/// The new transfer in this transaction: its token, the output that holds it, and what that says.
fn opened(
  self: Transaction,
  policy: PolicyId,
) -> (ByteArray, Output, BridgeDatum) {
  expect [Pair(id, 1)] = tx.minted_under(self, policy)
  let output = tx.output_with(self.outputs, policy, id)
  expect InlineDatum(datum) = output.datum
  expect datum: BridgeDatum = datum
  (id, output, datum)
}

/// A transfer's output at this script. Its token proves that the datum was checked when it was made.
fn held(input: Input, policy: PolicyId) -> (ByteArray, BridgeDatum) {
  let tokens: Data = assets.tokens(input.output.value, policy)
  expect tokens: Pairs<ByteArray, Int> = tokens
  expect [Pair(id, 1)] = tokens
  expect InlineDatum(datum) = input.output.datum
  expect datum: BridgeDatum = datum
  (id, datum)
}

/// The bridge's state, which transfers only read.
fn state_of(self: Transaction, policy: PolicyId) -> BridgeState {
  let holder = tx.input_with(self.reference_inputs, policy, bridge_names.bridge)
  expect InlineDatum(datum) = holder.output.datum
  expect State(state): BridgeDatum = datum
  state
}

fn own_inputs(self: Transaction, own_reference: OutputReference) -> List<Input> {
  expect Some(own) = transaction.find_input(self.inputs, own_reference)
  let here = own.output.address.payment_credential
  list.filter(
    self.inputs,
    fn(input) { input.output.address.payment_credential == here },
  )
}

fn ada_of(input: Input) -> Assets {
  assets.from_lovelace(assets.lovelace_of(input.output.value))
}

fn deposit_value(
  policy: PolicyId,
  controller: ScriptHash,
  id: ByteArray,
  amount: Int,
) -> Assets {
  assets.from_asset(policy, id, 1) |> assets.add(controller, names.xfn, amount)
}

// ---------------------------------------------------------------- checks

/// `InterledgerBridge` makes the same demands of every transfer.
fn has_sound_terms(t: Transfer) -> Bool {
  and {
    t.amount > 0,
    t.amount <= max_supply,
    t.minimum_recipient_amount >= 0,
    t.minimum_recipient_amount <= t.amount,
    !protocol.is_zero(t.hashlock),
    t.refund_after > 0,
    t.burn_before > t.refund_after,
  }
}

fn is_outside(who: Credential, policy: PolicyId, controller: ScriptHash) -> Bool {
  who != Script(policy) && who != Script(controller)
}

fn is_preimage(preimage: ByteArray, hashlock: ByteArray) -> Bool {
  bytearray.length(preimage) == 32 && crypto.sha2_256(preimage) == hashlock
}

/// Whether the controller runs in this transaction and was given the same action.
fn is_controller_given(
  self: Transaction,
  controller: ScriptHash,
  wanted: BridgeAction,
) -> Bool {
  let holder = tx.input_with(self.inputs, controller, names.controller)
  expect Some(redeemer) = pairs.get_first(
    self.redeemers,
    Spend(holder.output_reference),
  )
  expect FromBridge { action, .. }: ControllerRedeemer = redeemer
  action == wanted
}

fn is_attested(
  self: Transaction,
  state: BridgeState,
  stage: Stage,
  local_chain_id: Int,
  policy: PolicyId,
  id: ByteArray,
  evidence: ByteArray,
  certificate: protocol.Certificate,
) -> Bool {
  let digest = protocol.attestation_digest(
    local_chain_id,
    protocol.script_party(policy, local_chain_id),
    stage,
    id,
    evidence,
    certificate.epoch,
    certificate.valid_until,
  )
  and {
    certificate.epoch == state.epoch,
    deadline.is_before(self.validity_range, certificate.valid_until),
    protocol.is_signed(state.validators, stage, digest, certificate),
  }
}

// ---------------------------------------------------------------- governance

fn kind_of(proposal: BridgeProposal) -> Int {
  when proposal is {
    BridgeAdmin(_) -> 0
    NewValidators(_) -> 1
    NewCounterpart(_) -> 2
  }
}

fn govern(
  self: Transaction,
  state: BridgeState,
  redeemer: BridgeRedeemer,
  counterpart_chain_id: Int,
) -> BridgeState {
  let range = self.validity_range
  when redeemer is {
    // Announce a change two days ahead. Administrator only.
    ProposeBridge(proposal) -> {
      expect tx.is_authorized(self, state.admin)
      expect is_sensible(state, proposal, counterpart_chain_id)
      BridgeState {
        ..state,
        pending: tx.propose(state.pending, proposal, kind_of, range),
      }
    }
    CancelBridge(kind) -> {
      expect
        tx.is_authorized(self, state.admin) || tx.is_authorized(
          self,
          state.guardian,
        )
      BridgeState { ..state, pending: tx.cancel(state.pending, kind, kind_of) }
    }
    // Anyone may carry out a proposal once it is ready, except that a new administrator has to take part.
    ActivateBridge(kind) -> {
      let (proposal, pending) = tx.activate(state.pending, kind, kind_of, range)
      when proposal is {
        BridgeAdmin(admin) -> {
          expect tx.is_authorized(self, admin)
          let guardian = if state.guardian == state.admin {
            admin
          } else {
            state.guardian
          }
          // Whatever the old administrator had announced is void.
          BridgeState { ..state, admin, guardian, pending: [] }
        }
        NewValidators(validators) ->
          BridgeState { ..state, validators, epoch: state.epoch + 1, pending }
        NewCounterpart(counterpart) -> {
          expect state.counterpart == None
          BridgeState { ..state, counterpart: Some(counterpart), pending }
        }
      }
    }
    SetGuardian(guardian) -> {
      expect tx.is_authorized(self, state.admin)
      expect party.is_valid_credential(guardian)
      BridgeState { ..state, guardian }
    }
    // Closing only takes away, so the guardian may do it too.
    CloseBridge -> {
      expect
        tx.is_authorized(self, state.admin) || tx.is_authorized(
          self,
          state.guardian,
        )
      expect !state.closed
      BridgeState { ..state, closed: True }
    }
    ReopenBridge -> {
      expect tx.is_authorized(self, state.admin)
      expect state.closed
      BridgeState { ..state, closed: False }
    }
    _ -> fail
  }
}

fn is_sensible(
  state: BridgeState,
  proposal: BridgeProposal,
  counterpart_chain_id: Int,
) -> Bool {
  when proposal is {
    BridgeAdmin(admin) ->
      party.is_valid_credential(admin) && admin != state.admin
    NewValidators(validators) -> protocol.valid_validators(validators)
    // Addresses on the other chain cannot be checked from here, only their form.
    NewCounterpart(Counterpart { bridge, token, chain_type }) -> and {
        state.counterpart == None,
        // EIP-155 IDs belong to EVM chains, assigned ones to all others.
        chain_type == protocol.evm == (
          counterpart_chain_id < protocol.first_assigned_chain_id
        ),
        protocol.is_valid_party(bridge, chain_type),
        protocol.is_valid_party(token, chain_type),
      }
  }
}
