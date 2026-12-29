//// Version 1 of the XFN bridge protocol: transfer IDs, receipts and the certificates validators sign.
////
//// Byte for byte what `InterledgerBridge` computes on an EVM chain. The tests check every hash against
//// `token/protocol/vectors.json`, which the EVM contract itself produced.
////
//// Amounts have 6 decimals and times are in seconds, on every chain.

use aiken/crypto.{ScriptHash}
use aiken/primitive/bytearray
use cardano/address.{
  Address, Credential, Inline, Pointer, Script, VerificationKey,
}
use cardano/transaction.{OutputReference}

/// 2 billion XFN, the cap on every chain.
pub const max_supply = 2_000_000_000_000_000

/// Account layouts, as in `ChainTypes.sol`.
pub const evm = 1

pub const raw32 = 2

pub const tagged20 = 3

/// Chains without an EIP-155 ID have one assigned by governance, from 2^32 up.
pub const first_assigned_chain_id = 4_294_967_296

/// 2^32 + 1815. Every other chain ID is a Cardano test network.
pub const cardano_mainnet = 4_294_969_111

/// Signature checks have to fit in one transaction with everything else.
pub const max_validators_per_group = 16

/// The 14 fields whose hash names a transfer. Accounts are 32-byte "parties" in the layout of their own chain.
pub type Transfer {
  source_chain_id: Int,
  source_bridge: ByteArray,
  source_token: ByteArray,
  destination_chain_id: Int,
  destination_bridge: ByteArray,
  destination_token: ByteArray,
  nonce: Int,
  depositor: ByteArray,
  recipient: ByteArray,
  amount: Int,
  minimum_recipient_amount: Int,
  hashlock: ByteArray,
  refund_after: Int,
  burn_before: Int,
}

/// Where a step happened on the other chain.
pub type Receipt {
  transaction_reference: ByteArray,
  index: Int,
  block_number: Int,
  block_hash: ByteArray,
}

/// A group's signatures line up with its keys: 64 bytes (r and s, low s), or empty for a validator who did not
/// sign. A group that is not asked is left out as an empty list.
pub type Certificate {
  epoch: Int,
  valid_until: Int,
  signatures_a: List<ByteArray>,
  signatures_b: List<ByteArray>,
}

/// Two separate groups of compressed secp256k1 keys. Plutus checks signatures against keys and cannot recover an
/// address from one, so keys are listed where other chains list the addresses of the same validators.
pub type Validators {
  group_a: List<ByteArray>,
  group_b: List<ByteArray>,
  quorum_a: Int,
  quorum_b: Int,
}

pub type Stage {
  LockFinalized
  RegistryFinalized
  AuthorizeBurn
  BurnFinalized
  RefundFinalized
}

// ---------------------------------------------------------------- hashes

const transfer_domain = crypto.keccak_256("FNX_BRIDGE_TRANSFER_V1")

const lock_finalized = crypto.keccak_256("LOCK_FINALIZED")

const registry_finalized = crypto.keccak_256("REGISTRY_FINALIZED")

const authorize_burn = crypto.keccak_256("AUTHORIZE_BURN")

const burn_finalized = crypto.keccak_256("BURN_FINALIZED")

const refund_finalized = crypto.keccak_256("REFUND_FINALIZED")

const attestation_type =
  crypto.keccak_256(
    "Attestation(bytes32 stage,bytes32 transferId,bytes32 evidenceHash,uint256 validatorEpoch,uint64 validUntil)",
  )

/// The part of the EIP-712 domain that is the same for every bridge outside the EVM.
const domain_prefix =
  crypto.keccak_256(
    "EIP712Domain(string name,string version,uint256 chainId,bytes32 salt)",
  )
    |> bytearray.concat(crypto.keccak_256("FortisNet Interledger Bridge"))
    |> bytearray.concat(crypto.keccak_256("1"))

/// A `uint256` as Solidity encodes it. Fails for a number that is negative or too large.
fn uint(value: Int) -> ByteArray {
  bytearray.from_int_big_endian(value, 32)
}

/// A `bytes32`.
fn word(value: ByteArray) -> ByteArray {
  expect bytearray.length(value) == 32
  value
}

pub fn transfer_id(t: Transfer) -> ByteArray {
  transfer_domain
    |> bytearray.concat(uint(t.source_chain_id))
    |> bytearray.concat(word(t.source_bridge))
    |> bytearray.concat(word(t.source_token))
    |> bytearray.concat(uint(t.destination_chain_id))
    |> bytearray.concat(word(t.destination_bridge))
    |> bytearray.concat(word(t.destination_token))
    |> bytearray.concat(uint(t.nonce))
    |> bytearray.concat(word(t.depositor))
    |> bytearray.concat(word(t.recipient))
    |> bytearray.concat(uint(t.amount))
    |> bytearray.concat(uint(t.minimum_recipient_amount))
    |> bytearray.concat(word(t.hashlock))
    |> bytearray.concat(uint(t.refund_after))
    |> bytearray.concat(uint(t.burn_before))
    |> crypto.keccak_256
}

/// Checks a receipt and encodes it.
fn receipt_bytes(r: Receipt) -> ByteArray {
  expect !is_zero(r.transaction_reference)
  expect !is_zero(r.block_hash)
  expect r.block_number > 0
  word(r.transaction_reference)
    |> bytearray.concat(uint(r.index))
    |> bytearray.concat(uint(r.block_number))
    |> bytearray.concat(word(r.block_hash))
}

pub fn receipt_hash(r: Receipt) -> ByteArray {
  crypto.keccak_256(receipt_bytes(r))
}

/// Evidence of a burn also carries the supply that was left on the source chain, for information.
pub fn evidence_hash(r: Receipt, supply_after_burn: Int) -> ByteArray {
  receipt_bytes(r)
    |> bytearray.concat(uint(supply_after_burn))
    |> crypto.keccak_256
}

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

/// What validators sign. An EVM bridge puts its address in the EIP-712 domain; this one puts its party in the
/// domain's `salt`.
pub fn attestation_digest(
  chain_id: Int,
  bridge: ByteArray,
  stage: Stage,
  id: ByteArray,
  evidence: ByteArray,
  epoch: Int,
  valid_until: Int,
) -> ByteArray {
  let domain = domain_prefix
    |> bytearray.concat(uint(chain_id))
    |> bytearray.concat(word(bridge))
    |> crypto.keccak_256
  let stage_hash = when stage is {
    LockFinalized -> lock_finalized
    RegistryFinalized -> registry_finalized
    AuthorizeBurn -> authorize_burn
    BurnFinalized -> burn_finalized
    RefundFinalized -> refund_finalized
  }
  let message = attestation_type
    |> bytearray.concat(stage_hash)
    |> bytearray.concat(word(id))
    |> bytearray.concat(word(evidence))
    |> bytearray.concat(uint(epoch))
    |> bytearray.concat(uint(valid_until))
    |> crypto.keccak_256
  #"1901"
    |> bytearray.concat(domain)
    |> bytearray.concat(message)
    |> crypto.keccak_256
}

// ---------------------------------------------------------------- certificates

/// Whether exactly the required number of validators signed. Who has to sign depends only on the step, so nobody
/// can ask for less.
pub fn is_signed(
  validators: Validators,
  stage: Stage,
  digest: ByteArray,
  certificate: Certificate,
) -> Bool {
  let Validators { group_a, group_b, quorum_a, quorum_b } = validators
  let Certificate { signatures_a, signatures_b, .. } = certificate
  let a = fn() { count(group_a, signatures_a, digest) == quorum_a }
  let b = fn() { count(group_b, signatures_b, digest) == quorum_b }
  when stage is {
    LockFinalized | RegistryFinalized -> a()
    AuthorizeBurn -> b()
    BurnFinalized | RefundFinalized -> a() && b()
  }
}

/// Walks both lists together, so each key counts at most once. A wrong signature fails the transaction.
fn count(
  keys: List<ByteArray>,
  signatures: List<ByteArray>,
  digest: ByteArray,
) -> Int {
  when keys is {
    [] -> {
      expect signatures == []
      0
    }
    [key, ..other_keys] -> {
      expect [signature, ..other_signatures] = signatures
      if signature == "" {
        count(other_keys, other_signatures, digest)
      } else {
        expect crypto.verify_ecdsa_signature(key, digest, signature)
        1 + count(other_keys, other_signatures, digest)
      }
    }
  }
}

pub fn valid_validators(v: Validators) -> Bool {
  and {
    valid_group(v.group_a, v.quorum_a),
    valid_group(v.group_b, v.quorum_b),
    distinct(append(v.group_a, v.group_b)),
  }
}

fn valid_group(keys: List<ByteArray>, quorum: Int) -> Bool {
  let size = length(keys)
  quorum > 0 && quorum <= size && size <= max_validators_per_group && all_keys(
    keys,
  )
}

/// A key has to be a real point on the curve: checking any signature against one that is not makes the whole
/// transaction fail, which would leave the group unable to act.
fn all_keys(keys: List<ByteArray>) -> Bool {
  when keys is {
    [] -> True
    [key, ..rest] -> {
      // The result does not matter: a malformed key ends the script here.
      let checked = crypto.verify_ecdsa_signature(
        key,
        probe_digest,
        probe_signature,
      )
      ( checked || !checked ) && all_keys(rest)
    }
  }
}

const probe_digest = bytearray.replicate(32, 1)

/// r = s = 1: well formed, signed by nobody.
const probe_signature =
  bytearray.concat(
    bytearray.from_int_big_endian(1, 32),
    bytearray.from_int_big_endian(1, 32),
  )

fn distinct(items: List<ByteArray>) -> Bool {
  when items is {
    [] -> True
    [item, ..rest] -> !member(rest, item) && distinct(rest)
  }
}

fn member(items: List<ByteArray>, wanted: ByteArray) -> Bool {
  when items is {
    [] -> False
    [item, ..rest] -> item == wanted || member(rest, wanted)
  }
}

fn append(left: List<ByteArray>, right: List<ByteArray>) -> List<ByteArray> {
  when left is {
    [] -> right
    [item, ..rest] -> [item, ..append(rest, right)]
  }
}

fn length(items: List<ByteArray>) -> Int {
  when items is {
    [] -> 0
    [_, ..rest] -> 1 + length(rest)
  }
}

// ---------------------------------------------------------------- parties

pub fn is_zero(bytes: ByteArray) -> Bool {
  bytearray.to_int_big_endian(bytes) == 0
}

/// `ChainTypes.isValidParty`.
pub fn is_valid_party(party: ByteArray, chain_type: Int) -> Bool {
  if bytearray.length(party) != 32 {
    False
  } else if chain_type == evm {
    is_zero(bytearray.take(party, 12)) && !is_zero(party)
  } else if chain_type == raw32 {
    !is_zero(party)
  } else if chain_type == tagged20 {
    // One flag byte, four bytes of destination tag, seven zero bytes, and the 20-byte account.
    let flag = bytearray.at(party, 0)
    and {
      !is_zero(bytearray.drop(party, 12)),
      is_zero(bytearray.slice(party, 5, 11)),
      flag == 1 || flag == 0 && is_zero(bytearray.slice(party, 1, 4)),
    }
  } else {
    False
  }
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

/// The party of a script's plain address.
pub fn script_party(script: ScriptHash, chain_id: Int) -> ByteArray {
  party_of(address.from_script(script), chain_id)
}

/// The party of a native token: BLAKE2b-256 of its policy ID and asset name.
pub fn token_party(policy: ScriptHash, name: ByteArray) -> ByteArray {
  crypto.blake2b_256(bytearray.concat(policy, name))
}

/// A transfer's nonce comes from an output that its transaction spends. No output is ever spent twice, so no
/// counter is needed and any number of people can lock at the same time.
pub fn nonce_of(spent: OutputReference) -> Int {
  spent.transaction_id
    |> bytearray.concat(bytearray.from_int_big_endian(spent.output_index, 4))
    |> crypto.blake2b_256
    |> bytearray.to_int_big_endian
}
