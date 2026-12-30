//// FortisNet Token (XFN) is a multichain digital token designed
//// for the AI agent economy with a 2 billion supply cap.
////
//// The policy cannot be changed, and nobody can freeze, take or block XFN.
////
//// - Website: https://fortisnet.io
//// - Contact: support@fortisnet.io
//// - Security contact: security@fortisnet.io

use aiken/collection/list
use aiken/collection/pairs
use aiken/crypto.{ScriptHash}
use aiken/merkle_patricia_forestry as forestry
use aiken/merkle_patricia_forestry.{Proof}
use cardano/address.{Address, Credential, Script}
use cardano/assets.{PolicyId}
use cardano/transaction.{
  InlineDatum, Output, OutputReference, Transaction, ValidityRange, Withdraw,
}
use xfn/token/names
use xfn/token/party
use xfn/token/supply.{max_supply}
use xfn/token/tx
use xfn/token/types.{
  ActivateController, Announce, Authorization, BridgeAction, BridgeBurn,
  BridgeMint, ByController, CancelController, Cip68Datum, ClearMinter,
  ControllerAdmin, ControllerProposal, ControllerRedeemer, ControllerState,
  CreateToken, FromBridge, HolderBurn, LowerMaxBridgeMint, MaxBridgeMint, Minter,
  Pause, ProposeController, RecoverFromController, SetBridgeFee, SetPauser,
  TokenRedeemer, Unpause,
}

/// Highest bridge fee: 2%.
const max_fee_bps = 200

/// Largest single bridge mint until governance changes it: 1,000,000 XFN.
const default_max_bridge_mint = 1_000_000_000_000

/// `seed` is an output that the creating transaction spends, which makes the policy unique and creation possible
/// only once. `nonce` does nothing. Any other one gives the policy another ID, so one can be looked for that gives
/// an ID of a wanted form; `deploy/vanity.mjs` does that.
validator controller(seed: OutputReference, _nonce: ByteArray) {
  mint(redeemer: TokenRedeemer, policy: PolicyId, self: Transaction) {
    when redeemer is {
      CreateToken -> is_created(self, seed, policy)
      ByController ->
        // Spending the state runs `spend` below, which checks the amounts.
        list.any(
          self.inputs,
          fn(input) {
            assets.quantity_of(input.output.value, policy, names.controller) == 1
          },
        )
      HolderBurn ->
        when tx.minted_under(self, policy) is {
          [Pair(name, quantity)] -> name == names.xfn && quantity < 0
          _ -> False
        }
    }
  }

  spend(
    _datum: Option<Data>,
    redeemer: ControllerRedeemer,
    own_reference: OutputReference,
    self: Transaction,
  ) {
    expect Some(input) = transaction.find_input(self.inputs, own_reference)
    expect Script(policy) = input.output.address.payment_credential
    when redeemer is {
      RecoverFromController -> {
        let holder = tx.input_with(
          self.reference_inputs,
          policy,
          names.controller,
        )
        expect InlineDatum(datum) = holder.output.datum
        expect state: ControllerState = datum
        and {
          tx.is_authorized(self, state.admin),
          // The metadata can never leave, so it can never change.
          assets.quantity_of(input.output.value, policy, names.metadata) == 0,
          assets.quantity_of(input.output.value, policy, names.controller) == 0,
          // Nor can a published script: transactions refer to it, and a mint for the bridge is too large without.
          input.output.reference_script == None,
        }
      }
      _ -> {
        expect
          assets.quantity_of(input.output.value, policy, names.controller) == 1
        expect InlineDatum(datum) = input.output.datum
        expect state: ControllerState = datum
        let (next, minted) = when redeemer is {
          FromBridge { action, proofs } ->
            from_bridge(self, policy, state, action, proofs)
          _ -> (govern(self, policy, state, redeemer), [])
        }
        let output = tx.output_with(self.outputs, policy, names.controller)
        and {
          tx.is_kept(output, input.output.address, input.output.value, next),
          tx.mints_exactly(self, policy, minted),
        }
      }
    }
  }

  else(_) {
    fail
  }
}

/// The transaction that creates XFN: the genesis supply, the state and the metadata, and nothing more.
fn is_created(
  self: Transaction,
  seed: OutputReference,
  policy: PolicyId,
) -> Bool {
  let here = address.from_script(policy)
  let output = tx.output_with(self.outputs, policy, names.controller)
  let metadata = tx.output_with(self.outputs, policy, names.metadata)
  let only_metadata: Data = assets.from_asset(policy, names.metadata, 1)
  expect InlineDatum(datum) = output.datum
  expect state: ControllerState = datum
  let initial = ControllerState {
    admin: state.admin,
    pauser: state.admin,
    supply: state.supply,
    minter: None,
    max_bridge_mint: default_max_bridge_mint,
    bridge_fee_bps: 0,
    treasury: None,
    paused: False,
    minted: forestry.root(forestry.empty),
    pending: [],
  }
  and {
    list.any(self.inputs, fn(input) { input.output_reference == seed }),
    party.is_valid_credential(state.admin),
    state.admin != Script(policy),
    state.supply > 0,
    state.supply <= max_supply,
    list.length(tx.minted_under(self, policy)) == 3,
    assets.quantity_of(self.mint, policy, names.xfn) == state.supply,
    assets.quantity_of(self.mint, policy, names.metadata) == 1,
    assets.quantity_of(self.mint, policy, names.controller) == 1,
    tx.is_kept(
      output,
      here,
      assets.from_asset(policy, names.controller, 1),
      initial,
    ),
    metadata.address == here,
    metadata.reference_script == None,
    // It stays for good, so it holds nothing but its token, and a datum that wallets can read.
    assets.match(metadata.value, only_metadata, fn(have, want) { have >= want }),
    is_metadata(metadata),
  }
}

/// Whether an output carries metadata in the form of CIP-68, version 1. What the metadata says is up to whoever
/// creates the token, and can never be corrected.
fn is_metadata(output: Output) -> Bool {
  when output.datum is {
    InlineDatum(datum) -> {
      expect Cip68Datum { version, .. }: Cip68Datum = datum
      version == 1
    }
    _ -> False
  }
}

// ---------------------------------------------------------------- bridge

/// Returns the next state and what the transaction has to mint or burn.
fn from_bridge(
  self: Transaction,
  policy: PolicyId,
  state: ControllerState,
  action: BridgeAction,
  proofs: List<Proof>,
) -> (ControllerState, Pairs<ByteArray, Int>) {
  // The bridge is a script; a withdrawal from its address makes the ledger run it.
  expect Some(minter) = state.minter
  expect Some(redeemer) = pairs.get_first(
    self.redeemers,
    Withdraw(Script(minter)),
  )
  expect authorization: Authorization<Data> = redeemer
  expect authorization.action == action
  when action is {
    BridgeMint {
      transfer_id,
      source_chain_id,
      burn_reference,
      burn_index,
      recipient,
      amount,
      minimum_recipient_amount,
    } -> {
      expect !state.paused
      expect amount > 0 && amount <= state.max_bridge_mint
      expect state.supply + amount <= max_supply
      expect recipient.payment_credential != Script(policy)
      expect recipient.payment_credential != Script(minter)
      // The treasury pays no fee to itself. A non-zero fee always comes with a treasury.
      let fee = when state.treasury is {
        Some(treasury) ->
          if treasury == recipient {
            0
          } else {
            amount * state.bridge_fee_bps / 10_000
          }
        _ -> 0
      }
      expect amount - fee >= minimum_recipient_amount
      let xfn = fn(quantity) { assets.from_asset(policy, names.xfn, quantity) }
      expect tx.is_paid(self.outputs, recipient, transfer_id, xfn(amount - fee))
      expect fee == 0 || {
          expect Some(treasury) = state.treasury
          tx.is_paid(self.outputs, treasury, transfer_id, xfn(fee))
        }
      // Inserting fails for a key that is already there.
      expect [transfer_proof, burn_proof] = proofs
      let burn = supply.source_burn_id(
        source_chain_id,
        burn_reference,
        burn_index,
      )
      let minted = forestry.from_root(state.minted)
        |> forestry.insert(
            names.transfer_key(transfer_id),
            burn,
            transfer_proof,
          )
        |> forestry.insert(names.burn_key(burn), transfer_id, burn_proof)
        |> forestry.root
      (
        ControllerState { ..state, supply: state.supply + amount, minted },
        [Pair(names.xfn, amount)],
      )
    }
    BridgeBurn { amount, .. } -> {
      expect amount > 0
      // Cannot go below zero: XFN only exists after it was added here.
      (
        ControllerState { ..state, supply: state.supply - amount },
        [Pair(names.xfn, -amount)],
      )
    }
  }
}

// ---------------------------------------------------------------- governance

const minter_kind = 1

fn kind_of(proposal: ControllerProposal) -> Int {
  when proposal is {
    ControllerAdmin(_) -> 0
    Minter(_) -> minter_kind
    MaxBridgeMint(_) -> 2
  }
}

fn govern(
  self: Transaction,
  policy: PolicyId,
  state: ControllerState,
  redeemer: ControllerRedeemer,
) -> ControllerState {
  let by_admin = fn() { tx.is_authorized(self, state.admin) }
  let by_admin_or_pauser = fn() {
    by_admin() || tx.is_authorized(self, state.pauser)
  }
  when redeemer is {
    // Announce a sensitive change two days ahead.
    ProposeController(proposal) -> {
      expect by_admin()
      expect is_sensible(policy, state, proposal)
      ControllerState {
        ..state,
        pending: tx.propose(
          state.pending,
          proposal,
          kind_of,
          self.validity_range,
        ),
      }
    }
    // Cancelling only takes away something that was never granted.
    // Anyone may clear away a proposal whose window is over.
    CancelController(kind) -> {
      expect
        by_admin_or_pauser() || tx.is_expired(
          state.pending,
          kind,
          kind_of,
          self.validity_range,
        )
      ControllerState {
        ..state,
        pending: tx.cancel(state.pending, kind, kind_of),
      }
    }
    ActivateController(kind) -> activate(self, state, kind, self.validity_range)
    LowerMaxBridgeMint(limit) -> {
      expect by_admin()
      expect limit > 0 && limit < state.max_bridge_mint
      ControllerState { ..state, max_bridge_mint: limit }
    }
    // Stop the bridge from minting and burning at once. A bridge that waits to be appointed is dropped with it, or
    // anyone could undo the stop by carrying out that proposal.
    ClearMinter -> {
      expect by_admin()
      expect state.minter != None
      ControllerState {
        ..state,
        minter: None,
        pending: list.filter(
          state.pending,
          fn(item) { kind_of(item.proposal) != minter_kind },
        ),
      }
    }
    SetBridgeFee { fee_bps, treasury } -> {
      expect by_admin()
      expect fee_bps >= 0 && fee_bps <= max_fee_bps
      expect is_treasury(policy, treasury, fee_bps)
      // A change that changes nothing only takes the state from whoever was about to use it.
      expect fee_bps != state.bridge_fee_bps || treasury != state.treasury
      ControllerState { ..state, bridge_fee_bps: fee_bps, treasury }
    }
    SetPauser(pauser) -> {
      expect by_admin()
      expect party.is_valid_credential(pauser)
      expect pauser != state.pauser
      // Whoever spends the state takes part as this script, and the bridge takes part in every mint and burn: as
      // pauser, either would let anyone pause.
      expect pauser != Script(policy) && !is_minter(state, pauser)
      ControllerState { ..state, pauser }
    }
    Pause -> {
      expect by_admin_or_pauser()
      expect !state.paused
      ControllerState { ..state, paused: True }
    }
    Unpause -> {
      expect by_admin()
      expect state.paused
      ControllerState { ..state, paused: False }
    }
    // The state stays as it is. A script cannot see a transaction's metadata, so what is announced there is not
    // checked here: that the administrator took part is all this says. Nobody else can, or they could keep the
    // state from whoever was about to use it.
    Announce -> {
      expect by_admin()
      state
    }
    FromBridge { .. } | RecoverFromController -> fail
  }
}

fn is_sensible(
  policy: PolicyId,
  state: ControllerState,
  proposal: ControllerProposal,
) -> Bool {
  when proposal is {
    ControllerAdmin(admin) -> and {
        party.is_valid_credential(admin),
        admin != state.admin,
        admin != Script(policy),
        !is_minter(state, admin),
      }
    Minter(minter) -> and {
        party.is_valid_credential(Script(minter)),
        minter != policy,
        Script(minter) != state.admin,
        Script(minter) != state.pauser,
        !is_minter(state, Script(minter)),
      }
    MaxBridgeMint(limit) -> limit > state.max_bridge_mint && limit <= max_supply
  }
}

fn is_minter(state: ControllerState, who: Credential) -> Bool {
  when state.minter is {
    Some(minter) -> who == Script(minter)
    None -> False
  }
}

fn is_treasury(
  policy: ScriptHash,
  treasury: Option<Address>,
  fee_bps: Int,
) -> Bool {
  when treasury is {
    None -> fee_bps == 0
    Some(treasury) -> {
      // Computing the party rejects an address that the ledger would.
      let party = party.party_of(treasury, party.cardano_mainnet)
      party != "" && treasury.payment_credential != Script(policy)
    }
  }
}

/// Anyone may carry out a proposal once it is ready, except that a new administrator has to take part.
fn activate(
  self: Transaction,
  state: ControllerState,
  kind: Int,
  range: ValidityRange,
) -> ControllerState {
  let (proposal, pending) = tx.activate(state.pending, kind, kind_of, range)
  when proposal is {
    ControllerAdmin(admin) -> {
      expect tx.is_authorized(self, admin)
      expect !is_minter(state, admin)
      // The old administrator keeps nothing: not the pause role, nor changes it had announced.
      let pauser = if state.pauser == state.admin {
        admin
      } else {
        state.pauser
      }
      ControllerState { ..state, admin, pauser, pending: [] }
    }
    Minter(minter) -> {
      expect Script(minter) != state.admin
      expect Script(minter) != state.pauser
      ControllerState { ..state, minter: Some(minter), pending }
    }
    MaxBridgeMint(limit) ->
      ControllerState { ..state, max_bridge_mint: limit, pending }
  }
}
