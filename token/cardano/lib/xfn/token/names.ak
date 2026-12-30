//// Names of the tokens the controller issues, and keys of its record of minted transfers.

use aiken/primitive/bytearray

/// XFN itself, with the CIP-67 label of a fungible token (333).
pub const xfn = #"0014df1058464e"

/// Holds XFN's metadata, with the CIP-67 label of a reference token (100). See CIP-68.
pub const metadata = #"000643b058464e"

/// Marks the one output that holds the controller's state.
pub const controller = "XFN_CONTROLLER"

/// Transfers and burns share one record; the prefix keeps them apart.
pub fn transfer_key(transfer_id: ByteArray) -> ByteArray {
  bytearray.push(transfer_id, 0)
}

pub fn burn_key(burn: ByteArray) -> ByteArray {
  bytearray.push(burn, 1)
}
