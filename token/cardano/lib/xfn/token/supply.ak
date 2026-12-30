//// How much XFN there can be, and how a burn on another chain is named so that it is minted here once.

use aiken/crypto
use aiken/primitive/bytearray
use xfn/token/party.{uint, word}

/// 2 billion XFN, the cap on every chain.
pub const max_supply = 2_000_000_000_000_000

/// `FortisNetToken.computeSourceBurnId` identifies a burn by the same three values.
pub fn source_burn_id(
  chain_id: Int,
  reference: ByteArray,
  index: Int,
) -> ByteArray {
  uint(chain_id)
    |> bytearray.concat(word(reference))
    |> bytearray.concat(uint(index))
    |> crypto.blake2b_256
}
