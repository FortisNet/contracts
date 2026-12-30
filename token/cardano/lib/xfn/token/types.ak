//// What the controller keeps on the ledger and how it is called, by its administrator and by its bridge.

use aiken/crypto.{ScriptHash}
use aiken/merkle_patricia_forestry.{Proof}
use cardano/address.{Address, Credential}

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
  /// Change nothing. The transaction shows that the administrator made it, and what it carries besides, such as a
  /// registration of the token in its metadata, is the administrator's word.
  Announce
}

/// The datum that holds a token's metadata under CIP-68: what wallets show, the version of that form, and a place
/// for data of the token's own, which XFN leaves empty.
pub type Cip68Datum {
  metadata: Data,
  version: Int,
  extra: Data,
}

pub type TokenRedeemer {
  /// Create the token, its state and its metadata. Once.
  CreateToken
  /// Mint or burn under the control of the state, which this transaction spends.
  ByController
  /// Any holder may burn XFN they own.
  HolderBurn
}
