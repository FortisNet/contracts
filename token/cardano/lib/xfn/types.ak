//// What the two scripts keep on the ledger and how they are called.

use aiken/crypto.{ScriptHash}
use aiken/merkle_patricia_forestry.{Proof}
use cardano/address.{Address, Credential}
use cardano/transaction.{OutputReference}
use xfn/protocol.{Certificate, Receipt, Transfer, Validators}

/// How the bridge asks the controller for a mint or a burn. Both scripts run in the same transaction and each
/// checks that the other was given exactly the same action.
pub type BridgeAction {
  BridgeMint {
    transfer_id: ByteArray,
    source_chain_id: Int,
    burn_reference: ByteArray,
    burn_index: Int,
    recipient: Address,
    amount: Int,
    minimum_recipient_amount: Int,
  }
  BridgeBurn { transfer_id: ByteArray, destination_chain_id: Int, amount: Int }
}

/// Redeemer of the bridge's withdrawal. The controller reads only `action`, so a later bridge is free to define
/// its own `witness`.
pub type Authorization<witness> {
  action: BridgeAction,
  witness: witness,
}

// ---------------------------------------------------------------- controller

pub type ControllerState {
  admin: Credential,
  /// May pause bridge mints and cancel proposals. Can never unpause or change anything.
  pauser: Credential,
  /// Minted minus burned through this script. XFN that holders burn themselves is not subtracted, so the supply
  /// in circulation is never above this number.
  supply: Int,
  /// The script that may mint and burn for the bridge.
  minter: Option<ScriptHash>,
  /// Largest single bridge mint.
  max_bridge_mint: Int,
  bridge_fee_bps: Int,
  treasury: Option<Address>,
  paused: Bool,
  /// Root of a Merkle Patricia Forestry of every transfer and every source burn that was minted.
  minted: ByteArray,
  /// At most one of each kind. Times are in milliseconds.
  pending: List<Pending<ControllerProposal>>,
}

pub type Pending<proposal> {
  proposal: proposal,
  ready_at: Int,
}

pub type ControllerProposal {
  /// Hand the administration over. The new administrator signs the activation.
  ControllerAdmin(Credential)
  Minter(ScriptHash)
  /// A higher limit for one bridge mint.
  MaxBridgeMint(Int)
}

pub type ControllerRedeemer {
  /// Mint or burn for the bridge. The proofs show that a transfer and its source burn are new; a burn needs none.
  FromBridge { action: BridgeAction, proofs: List<Proof> }
  ProposeController(ControllerProposal)
  /// By kind: 0 administrator, 1 minter, 2 mint limit.
  CancelController(Int)
  ActivateController(Int)
  LowerMaxBridgeMint(Int)
  ClearMinter
  SetBridgeFee { fee_bps: Int, treasury: Option<Address> }
  SetPauser(Credential)
  Pause
  Unpause
  /// Take out something that was sent to the script by mistake.
  RecoverFromController
}

pub type TokenRedeemer {
  /// Create the token, its state and its metadata. Once.
  CreateToken
  /// Mint or burn under the control of the state, which this transaction spends.
  ByController
  /// Any holder may burn XFN they own.
  HolderBurn
}

// ---------------------------------------------------------------- bridge

pub type BridgeState {
  admin: Credential,
  /// May cancel proposals and close the bridge. Can never reopen it or change anything.
  guardian: Credential,
  validators: Validators,
  epoch: Int,
  /// Absent until the bridge is paired; permanent afterwards.
  counterpart: Option<Counterpart>,
  /// While closed, nothing new is locked or registered. Transfers under way finish as usual.
  closed: Bool,
  pending: List<Pending<BridgeProposal>>,
}

/// The bridge that a bridge replaces, and the bridge on the other chain that one was paired with. Both as parties.
pub type Predecessor {
  bridge: ByteArray,
  counterpart: ByteArray,
}

pub type Counterpart {
  bridge: ByteArray,
  token: ByteArray,
  /// Account layout of the other chain.
  chain_type: Int,
}

pub type BridgeProposal {
  BridgeAdmin(Credential)
  /// Replace both validator groups. Certificates of the old groups stop working.
  NewValidators(Validators)
  /// Pair with the bridge and token on the other chain. Once.
  NewCounterpart(Counterpart)
}

/// Everything at the bridge's address that holds one of its tokens has one of these.
pub type BridgeDatum {
  State(BridgeState)
  Leaving(Deposit)
  Arriving(Registration)
}

/// A transfer leaving Cardano, with the XFN it locks.
pub type Deposit {
  transfer: Transfer,
  /// Where a refund goes; `transfer.depositor` is its party.
  depositor: Address,
  /// Set once the transfer is registered on the other chain.
  registry_receipt_hash: Option<ByteArray>,
}

/// A transfer arriving on Cardano.
pub type Registration {
  transfer: Transfer,
  /// `transfer.recipient` is the party of this address.
  recipient: Address,
  lock_receipt: Receipt,
  /// Gets the ada back if the transfer is cancelled. When it is minted, the ada goes to the recipient.
  registered_by: Address,
}

pub type BridgeRedeemer {
  /// The bridge's withdrawal in this transaction checks everything.
  ByWithdrawal
  MarkProcessing { receipt: Receipt, certificate: Certificate }
  Refund
  CancelRegistration { receipt: Receipt, certificate: Certificate }
  ProposeBridge(BridgeProposal)
  /// By kind: 0 administrator, 1 validators, 2 pairing.
  CancelBridge(Int)
  ActivateBridge(Int)
  SetGuardian(Credential)
  RecoverFromBridge
  /// Take no new transfers, for example before the bridge is replaced.
  CloseBridge
  ReopenBridge
}

pub type BridgeTokenRedeemer {
  CreateBridge
  /// `spent` is any output this transaction spends; it gives the transfer its nonce.
  Lock { spent: OutputReference }
  Register { certificate: Certificate }
  /// Burn the token of a finished transfer.
  Close
}

pub type Witness {
  BurnWitness { preimage: ByteArray, certificate: Certificate }
  MintWitness {
    receipt: Receipt,
    supply_after_burn: Int,
    certificate: Certificate,
  }
  /// For a transfer that was addressed to the bridge this one replaced. `transfer.recipient` is the party of
  /// `recipient`.
  InheritedMintWitness {
    transfer: Transfer,
    recipient: Address,
    receipt: Receipt,
    supply_after_burn: Int,
    certificate: Certificate,
  }
}
