//// Compares every hash with the ones the EVM contract produced, and checks parties and certificates.

use aiken/collection/list
use aiken/primitive/bytearray
use cardano/address.{Address, Inline, Pointer, Script, VerificationKey}
use cardano/transaction.{OutputReference}
use xfn/fixtures
use xfn/protocol.{
  BurnFinalized, Certificate, LockFinalized, Receipt, Transfer, Validators,
}

const key = bytearray.replicate(28, 0xa1)

const stake = bytearray.replicate(28, 0x57)

test hashes_match_the_evm_contract() {
  let (receipt, receipt_hash, supply, evidence) = fixtures.evm_receipt
  let (chain, salt, id, evidence_again, epoch, valid_until, digest) = fixtures.evm_attestation
  and {
    list.length(fixtures.evm_transfers) == 8,
    list.all(
      fixtures.evm_transfers,
      fn(vector) { protocol.transfer_id(vector.1st) == vector.2nd },
    ),
    protocol.receipt_hash(receipt) == receipt_hash,
    protocol.evidence_hash(receipt, supply) == evidence,
    protocol.attestation_digest(
      chain,
      salt,
      BurnFinalized,
      id,
      evidence_again,
      epoch,
      valid_until,
    ) == digest,
  }
}

test every_field_changes_the_id() {
  let t = fixtures.outgoing
  let id = protocol.transfer_id(t)
  let other = bytearray.replicate(32, 9)
  list.all(
    [
      Transfer { ..t, source_chain_id: 5 },
      Transfer { ..t, source_bridge: other },
      Transfer { ..t, source_token: other },
      Transfer { ..t, destination_chain_id: 5 },
      Transfer { ..t, destination_bridge: other },
      Transfer { ..t, destination_token: other },
      Transfer { ..t, nonce: 5 },
      Transfer { ..t, depositor: other },
      Transfer { ..t, recipient: other },
      Transfer { ..t, amount: 5 },
      Transfer { ..t, minimum_recipient_amount: 5 },
      Transfer { ..t, hashlock: other },
      Transfer { ..t, refund_after: 5 },
      Transfer { ..t, burn_before: 5 },
    ],
    fn(changed) { protocol.transfer_id(changed) != id },
  )
}

test a_short_party_has_no_id() fail {
  let t = Transfer { ..fixtures.outgoing, recipient: #"01" }
  protocol.transfer_id(t) != ""
}

test a_negative_amount_has_no_id() fail {
  let t = Transfer { ..fixtures.outgoing, amount: -1 }
  protocol.transfer_id(t) != ""
}

test a_receipt_names_a_transaction() fail {
  let r = Receipt {
    ..fixtures.receipt,
    transaction_reference: bytearray.replicate(32, 0),
  }
  protocol.receipt_hash(r) != ""
}

test a_receipt_names_a_block() fail {
  protocol.receipt_hash(Receipt { ..fixtures.receipt, block_number: 0 }) != ""
}

test parties_of_other_chains() {
  let evm = bytearray.concat(
    bytearray.replicate(12, 0),
    bytearray.replicate(20, 7),
  )
  let tagged = #"0100000007"
    |> bytearray.concat(bytearray.replicate(7, 0))
    |> bytearray.concat(bytearray.replicate(20, 7))
  let zero = bytearray.replicate(32, 0)
  and {
    protocol.is_valid_party(evm, protocol.evm),
    protocol.is_valid_party(evm, protocol.tagged20),
    protocol.is_valid_party(tagged, protocol.tagged20),
    protocol.is_valid_party(tagged, protocol.raw32),
    !protocol.is_valid_party(tagged, protocol.evm),
    !protocol.is_valid_party(zero, protocol.evm),
    !protocol.is_valid_party(zero, protocol.raw32),
    !protocol.is_valid_party(zero, protocol.tagged20),
    !protocol.is_valid_party(evm, 0),
    !protocol.is_valid_party(evm, 4),
    !protocol.is_valid_party(bytearray.drop(evm, 1), protocol.evm),
    // A tag without its flag, an unknown flag, and a reserved byte that is not zero.
    !protocol.is_valid_party(
      bytearray.push(bytearray.drop(tagged, 1), 0),
      protocol.tagged20,
    ),
    !protocol.is_valid_party(
      bytearray.push(bytearray.drop(tagged, 1), 2),
      protocol.tagged20,
    ),
    !protocol.is_valid_party(
      #"010000000701"
        |> bytearray.concat(bytearray.replicate(6, 0))
        |> bytearray.concat(bytearray.replicate(20, 7)),
      protocol.tagged20,
    ),
    // A tag but no account.
    !protocol.is_valid_party(
      #"01" |> bytearray.concat(bytearray.replicate(31, 0)),
      protocol.tagged20,
    ),
  }
}

test every_kind_of_address_has_its_own_party() {
  let of = fn(payment, stake) {
    protocol.party_of(
      Address { payment_credential: payment, stake_credential: stake },
      protocol.cardano_mainnet,
    )
  }
  let all = [
    of(VerificationKey(key), None),
    of(Script(key), None),
    of(VerificationKey(key), Some(Inline(VerificationKey(stake)))),
    of(Script(key), Some(Inline(VerificationKey(stake)))),
    of(VerificationKey(key), Some(Inline(Script(stake)))),
    of(Script(key), Some(Inline(Script(stake)))),
    protocol.party_of(address.from_verification_key(key), 1815),
  ]
  and {
    list.length(list.unique(all)) == 7,
    // From the JavaScript fixtures.
    of(VerificationKey(key), Some(Inline(VerificationKey(stake)))) == fixtures.outgoing.depositor,
  }
}

test pointer_addresses_are_refused() fail {
  let pointer = Pointer {
    slot_number: 1,
    transaction_index: 1,
    certificate_index: 1,
  }
  protocol.party_of(
    Address {
      payment_credential: VerificationKey(key),
      stake_credential: Some(pointer),
    },
    1,
  ) != ""
}

test impossible_addresses_are_refused() fail {
  protocol.party_of(address.from_verification_key(#"a1"), 1) != ""
}

test nonces_match_javascript() {
  protocol.nonce_of(
    OutputReference {
      transaction_id: bytearray.replicate(32, 0xee),
      output_index: 3,
    },
  ) == fixtures.outgoing.nonce
}

// ---------------------------------------------------------------- certificates

const validators =
  Validators {
    group_a: fixtures.group_a,
    group_b: fixtures.group_b,
    quorum_a: 2,
    quorum_b: 2,
  }

const digest =
  protocol.attestation_digest(
    protocol.cardano_mainnet,
    fixtures.bridge_party,
    BurnFinalized,
    fixtures.incoming_id,
    protocol.evidence_hash(fixtures.receipt, 77),
    1,
    5_000,
  )

fn signed(certificate: Certificate) -> Bool {
  protocol.is_signed(validators, BurnFinalized, digest, certificate)
}

test both_groups_sign_a_burn() {
  signed(fixtures.burn_finalized)
}

test one_group_is_not_enough() fail {
  signed(Certificate { ..fixtures.burn_finalized, signatures_b: [] })
}

test one_signature_is_not_enough() {
  expect [first, ..] = fixtures.burn_finalized.signatures_a
  !signed(
    Certificate { ..fixtures.burn_finalized, signatures_a: [first, "", ""] },
  )
}

test nobody_counts_twice() fail {
  expect [first, ..] = fixtures.burn_finalized.signatures_a
  signed(
    Certificate { ..fixtures.burn_finalized, signatures_a: [first, first, ""] },
  )
}

test the_other_group_does_not_count() fail {
  signed(
    Certificate {
      ..fixtures.burn_finalized,
      signatures_b: fixtures.burn_finalized.signatures_a,
    },
  )
}

test too_many_signatures() fail {
  let c = fixtures.burn_finalized
  signed(Certificate { ..c, signatures_a: list.concat(c.signatures_a, [""]) })
}

test signatures_are_for_one_message() fail {
  protocol.is_signed(validators, LockFinalized, digest, fixtures.lock_finalized)
}

test sound_validators() {
  let one = Validators { ..validators, quorum_a: 1, quorum_b: 1 }
  and {
    protocol.valid_validators(validators),
    protocol.valid_validators(one),
    !protocol.valid_validators(Validators { ..validators, quorum_a: 0 }),
    !protocol.valid_validators(Validators { ..validators, quorum_b: 4 }),
    !protocol.valid_validators(Validators { ..validators, group_a: [] }),
    !protocol.valid_validators(
      Validators { ..validators, group_b: validators.group_a },
    ),
  }
}

test a_key_that_is_not_on_the_curve() fail {
  // No point has x = 5.
  let bad = bytearray.push(bytearray.from_int_big_endian(5, 32), 2)
  protocol.valid_validators(
    Validators { ..validators, group_a: [bad], quorum_a: 1 },
  )
}

test an_uncompressed_key() fail {
  protocol.valid_validators(
    Validators {
      ..validators,
      group_a: [bytearray.replicate(65, 4)],
      quorum_a: 1,
    },
  )
}

test a_receipt_names_a_block_hash() fail {
  let r = Receipt { ..fixtures.receipt, block_hash: bytearray.replicate(32, 0) }
  protocol.receipt_hash(r) != ""
}

test a_party_is_32_bytes() {
  let short = bytearray.concat(
    bytearray.replicate(12, 0),
    bytearray.replicate(19, 7),
  )
  let long = bytearray.concat(
    bytearray.replicate(12, 0),
    bytearray.replicate(21, 7),
  )
  and {
    !protocol.is_valid_party(short, protocol.evm),
    !protocol.is_valid_party(long, protocol.evm),
    !protocol.is_valid_party(short, protocol.raw32),
    !protocol.is_valid_party(long, protocol.raw32),
  }
}

test a_group_has_at_most_16_validators() {
  expect [_, ..sixteen] = fixtures.many_keys
  and {
    protocol.valid_validators(Validators { ..validators, group_a: sixteen }),
    !protocol.valid_validators(
      Validators { ..validators, group_a: fixtures.many_keys },
    ),
  }
}

test every_key_is_checked() fail {
  // No point has x = 5. The first key is a good one.
  let bad = bytearray.push(bytearray.from_int_big_endian(5, 32), 2)
  expect [good, ..] = fixtures.group_a
  protocol.valid_validators(
    Validators { ..validators, group_a: [good, bad], quorum_a: 1 },
  )
}

test a_validator_is_listed_once() {
  expect [first, second, ..] = fixtures.group_a
  !protocol.valid_validators(
    Validators { ..validators, group_a: [first, second, second] },
  )
}
