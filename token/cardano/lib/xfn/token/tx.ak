//// Reading a transaction.

use aiken/collection/list
use aiken/collection/pairs
use aiken/interval.{Finite}
use cardano/address.{Address, Credential, Script, VerificationKey}
use cardano/assets.{AssetName, Assets, PolicyId}
use cardano/transaction.{InlineDatum, Input, Output, Transaction, ValidityRange}
use xfn/token/types.{Pending}

/// Two days between announcing a sensitive change and being able to make it, and seven days to make it in.
pub const config_delay = 172_800_000

pub const proposal_window = 604_800_000

/// The first moment, in milliseconds, at which the transaction is certainly no longer valid. Scripts cannot see
/// the time, only the window the ledger enforces, so "before" has to hold for the end of the window.
pub fn end_of(range: ValidityRange) -> Int {
  expect Finite(end) = range.upper_bound.bound_type
  if range.upper_bound.is_inclusive {
    end + 1
  } else {
    end
  }
}

/// The first moment at which the transaction can be valid; "after" has to hold for it.
pub fn start_of(range: ValidityRange) -> Int {
  expect Finite(start) = range.lower_bound.bound_type
  start
}

/// A key signs the transaction. A script, such as a native multisig, takes part by spending one of its outputs or
/// by a withdrawal; either makes the ledger run it.
pub fn is_authorized(self: Transaction, who: Credential) -> Bool {
  when who is {
    VerificationKey(hash) -> list.has(self.extra_signatories, hash)
    Script(_) -> or {
        pairs.has_key(self.withdrawals, who),
        list.any(
          self.inputs,
          fn(input) { input.output.address.payment_credential == who },
        ),
      }
  }
}

/// The input that holds an NFT.
pub fn input_with(
  inputs: List<Input>,
  policy: PolicyId,
  name: AssetName,
) -> Input {
  expect Some(input) = list.find(
    inputs,
    fn(input) { holds(input.output, policy, name) },
  )
  input
}

/// The output that holds an NFT. There is only one of each NFT, so there is only one such output.
pub fn output_with(
  outputs: List<Output>,
  policy: PolicyId,
  name: AssetName,
) -> Output {
  expect Some(output) = list.find(
    outputs,
    fn(output) { holds(output, policy, name) },
  )
  output
}

fn holds(output: Output, policy: PolicyId, name: AssetName) -> Bool {
  assets.quantity_of(output.value, policy, name) == 1
}

/// Whether an output sits at a script's plain address and holds exactly `value`, with at least that much ada, and
/// `datum`. Nothing else may be added to it, or somebody could make it too large to spend.
pub fn is_kept(
  output: Output,
  address: Address,
  value: Assets,
  datum: Data,
) -> Bool {
  let expected: Data = value
  and {
    output.address == address,
    output.datum == InlineDatum(datum),
    output.reference_script == None,
    assets.match(output.value, expected, fn(have, want) { have >= want }),
  }
}

/// Whether `address` is paid `value` in an output marked with the transfer's ID. The mark keeps one payment from
/// counting for two purposes, in this script or in any other that marks its payments.
pub fn is_paid(
  outputs: List<Output>,
  address: Address,
  transfer_id: ByteArray,
  value: Assets,
) -> Bool {
  let mark: Data = transfer_id
  list.any(outputs, fn(output) { is_kept(output, address, value, mark) })
}

/// Whether an output carries its datum itself, so that whoever spends it can read it.
pub fn has_inline_datum(output: Output) -> Bool {
  when output.datum is {
    InlineDatum(_) -> True
    _ -> False
  }
}

/// The exact tokens a transaction mints and burns under a policy.
pub fn mints_exactly(
  self: Transaction,
  policy: PolicyId,
  expected: Pairs<AssetName, Int>,
) -> Bool {
  minted_under(self, policy) == expected
}

pub fn minted_under(
  self: Transaction,
  policy: PolicyId,
) -> Pairs<AssetName, Int> {
  let tokens: Data = assets.tokens(self.mint, policy)
  expect tokens: Pairs<AssetName, Int> = tokens
  tokens
}

// ---------------------------------------------------------------- proposals

/// Adds a proposal, in place of a waiting one of the same kind.
pub fn propose(
  pending: List<Pending<p>>,
  proposal: p,
  kind_of: fn(p) -> Int,
  range: ValidityRange,
) -> List<Pending<p>> {
  [
    Pending { proposal, ready_at: end_of(range) + config_delay },
    ..without(pending, kind_of(proposal), kind_of)
  ]
}

/// Removes the waiting proposal of a kind. Fails if there is none.
pub fn cancel(
  pending: List<Pending<p>>,
  kind: Int,
  kind_of: fn(p) -> Int,
) -> List<Pending<p>> {
  let rest = without(pending, kind, kind_of)
  expect list.length(rest) < list.length(pending)
  rest
}

/// Whether the waiting proposal of a kind can no longer be carried out, because its window is over. Fails if there
/// is none.
pub fn is_expired(
  pending: List<Pending<p>>,
  kind: Int,
  kind_of: fn(p) -> Int,
  range: ValidityRange,
) -> Bool {
  expect Some(Pending { ready_at, .. }) = list.find(
    pending,
    fn(item) { kind_of(item.proposal) == kind },
  )
  start_of(range) > ready_at + proposal_window
}

/// Takes out the waiting proposal of a kind, if this is within its window.
pub fn activate(
  pending: List<Pending<p>>,
  kind: Int,
  kind_of: fn(p) -> Int,
  range: ValidityRange,
) -> (p, List<Pending<p>>) {
  expect Some(Pending { proposal, ready_at }) = list.find(
    pending,
    fn(item) { kind_of(item.proposal) == kind },
  )
  expect start_of(range) >= ready_at
  expect end_of(range) <= ready_at + proposal_window
  (proposal, without(pending, kind, kind_of))
}

fn without(
  pending: List<Pending<p>>,
  kind: Int,
  kind_of: fn(p) -> Int,
) -> List<Pending<p>> {
  list.filter(pending, fn(item) { kind_of(item.proposal) != kind })
}
