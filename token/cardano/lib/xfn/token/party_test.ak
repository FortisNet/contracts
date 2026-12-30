//// The party of a Cardano address, and what is no address.

use aiken/collection/list
use aiken/primitive/bytearray
use cardano/address.{Address, Inline, Pointer, Script, VerificationKey}
use xfn/token/party

const key = bytearray.replicate(28, 0xa1)

const stake = bytearray.replicate(28, 0x57)

test every_kind_of_address_has_its_own_party() {
  let of = fn(payment, stake) {
    party.party_of(
      Address { payment_credential: payment, stake_credential: stake },
      party.cardano_mainnet,
    )
  }
  let all = [
    of(VerificationKey(key), None),
    of(Script(key), None),
    of(VerificationKey(key), Some(Inline(VerificationKey(stake)))),
    of(Script(key), Some(Inline(VerificationKey(stake)))),
    of(VerificationKey(key), Some(Inline(Script(stake)))),
    of(Script(key), Some(Inline(Script(stake)))),
    party.party_of(address.from_verification_key(key), 1815),
  ]
  list.length(list.unique(all)) == 7
}

test pointer_addresses_are_refused() fail {
  let pointer = Pointer {
    slot_number: 1,
    transaction_index: 1,
    certificate_index: 1,
  }
  party.party_of(
    Address {
      payment_credential: VerificationKey(key),
      stake_credential: Some(pointer),
    },
    1,
  ) != ""
}

test impossible_addresses_are_refused() fail {
  party.party_of(address.from_verification_key(#"a1"), 1) != ""
}

test a_word_is_32_bytes() fail {
  party.word(bytearray.replicate(31, 1)) != ""
}

test a_number_is_not_negative() fail {
  party.uint(-1) != ""
}
