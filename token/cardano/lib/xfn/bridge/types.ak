//// What the bridge keeps on the ledger and how it is called.

use cardano/address.{Address, Credential}
use cardano/transaction.{OutputReference}
use xfn/bridge/protocol.{Certificate, Receipt, Transfer, Validators}
use xfn/token/types.{Pending}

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
