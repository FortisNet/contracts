//// A transfer's deadlines, which are in seconds as on every chain, against the window of a transaction.

use cardano/transaction.{ValidityRange}
use xfn/token/tx

/// `block.timestamp < seconds` on an EVM chain.
pub fn is_before(range: ValidityRange, seconds: Int) -> Bool {
  tx.end_of(range) <= seconds * 1000
}

/// `block.timestamp >= seconds` on an EVM chain.
pub fn is_from(range: ValidityRange, seconds: Int) -> Bool {
  tx.start_of(range) >= seconds * 1000
}
