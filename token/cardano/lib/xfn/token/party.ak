//// Numbers and accounts in the form that every chain XFN lives on shares: 32 bytes each.

use aiken/crypto
use aiken/primitive/bytearray
use cardano/address.{
  Address, Credential, Inline, Pointer, Script, VerificationKey,
}

/// 2^32 + 1815. Every other chain ID is a Cardano test network.
pub const cardano_mainnet = 4_294_969_111

/// A `uint256` as Solidity encodes it. Fails for a number that is negative or too large.
pub fn uint(value: Int) -> ByteArray {
  bytearray.from_int_big_endian(value, 32)
}

/// A `bytes32`.
pub fn word(value: ByteArray) -> ByteArray {
  expect bytearray.length(value) == 32
  value
}

/// The party of a Cardano address: BLAKE2b-256 of its bytes (CIP-19), which do not fit in 32 bytes themselves.
/// It covers the staking part, so the owner's staking rights cannot be exchanged on the way. Fails for an address
/// the ledger would reject and for the obsolete pointer addresses.
pub fn party_of(address: Address, chain_id: Int) -> ByteArray {
  let network = if chain_id == cardano_mainnet {
    1
  } else {
    0
  }
  let (payment_kind, payment) = credential(address.payment_credential)
  let (stake_kind, stake) = when address.stake_credential is {
    None -> (6, "")
    Some(Inline(stake)) -> {
      let (kind, hash) = credential(stake)
      (2 * kind, hash)
    }
    Some(Pointer { .. }) -> fail
  }
  bytearray.concat(payment, stake)
    |> bytearray.push(16 * ( payment_kind + stake_kind ) + network)
    |> crypto.blake2b_256
}

fn credential(value: Credential) -> (Int, ByteArray) {
  let (kind, hash) = when value is {
    VerificationKey(hash) -> (0, hash)
    Script(hash) -> (1, hash)
  }
  expect bytearray.length(hash) == 28
  (kind, hash)
}

/// Whether the ledger can hold such a credential.
pub fn is_valid_credential(value: Credential) -> Bool {
  credential(value).1st >= 0
}
