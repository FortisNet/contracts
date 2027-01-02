//! Version 1 of the XFN bridge protocol, byte for byte as `InterledgerBridge` implements it on EVM chains.
//!
//! Everything validators sign and both sides hash is the Solidity ABI encoding of fixed-size fields: one
//! 32-byte big-endian word per field. `../../protocol/vectors.json`, computed by the EVM contract itself, is
//! what this crate is tested against.
//!
//! Amounts are in protocol units, 6 decimals, as on every other chain. Classic Stellar assets have 7, so the
//! controller multiplies by `STELLAR_UNITS` where it touches the token and nowhere else does.
#![no_std]

use soroban_sdk::{address_payload::AddressPayload, contractclient, contracttype, Address, Bytes, BytesN, Env, Vec};

/// Most XFN this deployment may have in circulation: 2 billion, in protocol units.
pub const MAX_SUPPLY: u128 = 2_000_000_000 * 1_000_000;
/// Stellar base units (7 decimals) in one protocol unit (6 decimals).
pub const STELLAR_UNITS: u128 = 10;
/// Wait between proposing a sensitive change and activating it.
pub const CONFIG_DELAY: u64 = 2 * 24 * 60 * 60;
/// How long a proposal that is ready may still be activated.
pub const PROPOSAL_WINDOW: u64 = 7 * 24 * 60 * 60;

/// Governance-assigned chain IDs start here; EIP-155 IDs are below. See `ChainTypes.sol`.
pub const FIRST_ASSIGNED_CHAIN_ID: u64 = 1 << 32;

/// Account layouts, as in `ChainTypes.sol`.
pub const UNREGISTERED: u32 = 0;
pub const EVM: u32 = 1;
pub const RAW32: u32 = 2;
pub const TAGGED20: u32 = 3;

/// A cross-chain transfer. Its hash is the transfer ID on both chains.
#[contracttype]
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Transfer {
    pub source_chain_id: u64,
    pub source_bridge: BytesN<32>,
    pub source_token: BytesN<32>,
    pub destination_chain_id: u64,
    pub destination_bridge: BytesN<32>,
    pub destination_token: BytesN<32>,
    /// A 256-bit number: some chains use a hash or an address with a counter here, so no smaller type holds it.
    pub nonce: BytesN<32>,
    pub depositor: BytesN<32>,
    pub recipient: BytesN<32>,
    pub amount: u128,
    pub minimum_recipient_amount: u128,
    /// SHA-256 of the depositor's 32-byte secret.
    pub hashlock: BytesN<32>,
    /// Unix seconds.
    pub refund_after: u64,
    pub burn_before: u64,
}

/// Where a finalized event happened. On Stellar `transaction_reference` is the transaction hash, `index` the
/// position of the event among that transaction's contract events, and the block is the ledger.
#[contracttype]
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Receipt {
    pub transaction_reference: BytesN<32>,
    pub index: u32,
    pub block_number: u64,
    pub block_hash: BytesN<32>,
}

#[contracttype]
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct BurnEvidence {
    pub receipt: Receipt,
    /// Source supply right after the burn. Informational.
    pub supply_after_burn: u128,
}

/// Signatures of one or both validator groups over one step of one transfer. Each is `r || s || v`, ordered
/// by signer address, and there must be exactly as many as the group's quorum.
#[contracttype]
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Certificate {
    pub epoch: u64,
    pub valid_until: u64,
    pub signatures_a: Vec<BytesN<65>>,
    pub signatures_b: Vec<BytesN<65>>,
}

/// The steps validators attest.
#[contracttype]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Stage {
    LockFinalized,
    RegistryFinalized,
    AuthorizeBurn,
    BurnFinalized,
    RefundFinalized,
}

impl Stage {
    fn name(self) -> &'static [u8] {
        match self {
            Stage::LockFinalized => b"LOCK_FINALIZED",
            Stage::RegistryFinalized => b"REGISTRY_FINALIZED",
            Stage::AuthorizeBurn => b"AUTHORIZE_BURN",
            Stage::BurnFinalized => b"BURN_FINALIZED",
            Stage::RefundFinalized => b"REFUND_FINALIZED",
        }
    }
}

/// What the bridge calls on the controller.
#[contractclient(name = "ControllerClient")]
pub trait ControllerInterface {
    fn token(env: Env) -> Address;
    fn chain_type(env: Env, chain_id: u64) -> u32;
    fn supply(env: Env) -> u128;
    fn mintable_by(env: Env, bridge: Address) -> u128;
    fn can_receive(env: Env, recipient: Address) -> bool;
    fn burn_for_bridge(env: Env, transfer_id: BytesN<32>, destination_chain_id: u64, amount: u128);
    #[allow(clippy::too_many_arguments)]
    fn mint_for_bridge(
        env: Env,
        transfer_id: BytesN<32>,
        source_chain_id: u64,
        source_burn_reference: BytesN<32>,
        source_burn_index: u32,
        recipient: Address,
        gross_amount: u128,
        minimum_recipient_amount: u128,
    ) -> (u128, u128);
}

// ---------------------------------------------------------------- ABI encoding

fn keccak(env: &Env, data: &Bytes) -> BytesN<32> {
    env.crypto().keccak256(data).to_bytes()
}

fn hash_text(env: &Env, text: &[u8]) -> BytesN<32> {
    keccak(env, &Bytes::from_slice(env, text))
}

fn push_number(words: &mut Bytes, value: u128) {
    words.extend_from_array(&[0; 16]);
    words.extend_from_array(&value.to_be_bytes());
}

fn push(words: &mut Bytes, value: &BytesN<32>) {
    words.append(value.as_ref());
}

/// A small number as a transfer's nonce.
pub fn nonce(env: &Env, value: u64) -> BytesN<32> {
    let mut bytes = [0; 32];
    bytes[24..].copy_from_slice(&value.to_be_bytes());
    BytesN::from_array(env, &bytes)
}

/// `InterledgerBridge.computeTransferId`.
pub fn transfer_id(env: &Env, t: &Transfer) -> BytesN<32> {
    let mut words = Bytes::new(env);
    push(&mut words, &hash_text(env, b"FNX_BRIDGE_TRANSFER_V1"));
    push_number(&mut words, t.source_chain_id.into());
    push(&mut words, &t.source_bridge);
    push(&mut words, &t.source_token);
    push_number(&mut words, t.destination_chain_id.into());
    push(&mut words, &t.destination_bridge);
    push(&mut words, &t.destination_token);
    push(&mut words, &t.nonce);
    push(&mut words, &t.depositor);
    push(&mut words, &t.recipient);
    push_number(&mut words, t.amount);
    push_number(&mut words, t.minimum_recipient_amount);
    push(&mut words, &t.hashlock);
    push_number(&mut words, t.refund_after.into());
    push_number(&mut words, t.burn_before.into());
    keccak(env, &words)
}

fn receipt_words(env: &Env, r: &Receipt) -> Bytes {
    let mut words = Bytes::new(env);
    push(&mut words, &r.transaction_reference);
    push_number(&mut words, r.index.into());
    push_number(&mut words, r.block_number.into());
    push(&mut words, &r.block_hash);
    words
}

pub fn receipt_hash(env: &Env, receipt: &Receipt) -> BytesN<32> {
    keccak(env, &receipt_words(env, receipt))
}

pub fn evidence_hash(env: &Env, evidence: &BurnEvidence) -> BytesN<32> {
    let mut words = receipt_words(env, &evidence.receipt);
    push_number(&mut words, evidence.supply_after_burn);
    keccak(env, &words)
}

/// The EIP-712 digest validators sign for a bridge on Stellar. The domain names the bridge by its 32-byte
/// party in `salt`, because it has no 20-byte `verifyingContract`. A contract's address also depends on the
/// Stellar network, so a testnet signature is never valid on the public network.
#[allow(clippy::too_many_arguments)]
pub fn attestation_digest(
    env: &Env,
    chain_id: u64,
    bridge: &BytesN<32>,
    stage: Stage,
    id: &BytesN<32>,
    evidence: &BytesN<32>,
    epoch: u64,
    valid_until: u64,
) -> BytesN<32> {
    let mut domain = Bytes::new(env);
    push(&mut domain, &hash_text(env, b"EIP712Domain(string name,string version,uint256 chainId,bytes32 salt)"));
    push(&mut domain, &hash_text(env, b"FortisNet Interledger Bridge"));
    push(&mut domain, &hash_text(env, b"1"));
    push_number(&mut domain, chain_id.into());
    push(&mut domain, bridge);

    let mut message = Bytes::new(env);
    push(
        &mut message,
        &hash_text(
            env,
            b"Attestation(bytes32 stage,bytes32 transferId,bytes32 evidenceHash,uint256 validatorEpoch,uint64 validUntil)",
        ),
    );
    push(&mut message, &hash_text(env, stage.name()));
    push(&mut message, id);
    push(&mut message, evidence);
    push_number(&mut message, epoch.into());
    push_number(&mut message, valid_until.into());

    let mut data = Bytes::from_array(env, &[0x19, 0x01]);
    push(&mut data, &keccak(env, &domain));
    push(&mut data, &keccak(env, &message));
    keccak(env, &data)
}

/// The Ethereum address that made `signature`, or `None` when its recovery byte is not 27 or 28. A signature
/// that is malformed in any other way, or has a high `s`, makes the host abort the transaction.
pub fn signer(env: &Env, digest: &BytesN<32>, signature: &BytesN<65>) -> Option<BytesN<20>> {
    let bytes = signature.to_array();
    let recovery = bytes[64].checked_sub(27).filter(|v| *v < 2)?;
    let mut rs = [0u8; 64];
    rs.copy_from_slice(&bytes[..64]);
    let key = env.crypto_hazmat().secp256k1_recover(digest, &BytesN::from_array(env, &rs), recovery.into()).to_array();
    let hash = env.crypto().keccak256(&Bytes::from_slice(env, &key[1..])).to_array();
    let mut address = [0u8; 20];
    address.copy_from_slice(&hash[12..]);
    Some(BytesN::from_array(env, &address))
}

// ---------------------------------------------------------------- parties

/// A Stellar address as a RAW32 party: an account's public key or a contract's ID.
pub fn party(address: &Address) -> BytesN<32> {
    // Only accounts and contracts can hold a balance or authorize a call, and the network hands a contract no
    // other kind of address. Should it ever, the call stops here.
    let (AddressPayload::AccountIdPublicKeyEd25519(bytes) | AddressPayload::ContractIdHash(bytes)) =
        AddressPayload::from_address(address).expect("unsupported address");
    bytes
}

/// The account a RAW32 recipient names. A party does not say whether it is an account or a contract, so
/// recipients are always accounts. A contract ID passed here names an account that does not exist, which
/// cannot receive XFN and is refused before anything is burned.
pub fn recipient_account(env: &Env, recipient: &BytesN<32>) -> Address {
    AddressPayload::AccountIdPublicKeyEd25519(recipient.clone()).to_address(env)
}

/// `ChainTypes.isValidParty`.
pub fn is_valid_party(party: &BytesN<32>, chain_type: u32) -> bool {
    let bytes = party.to_array();
    let zero = |range: &[u8]| range.iter().all(|b| *b == 0);
    match chain_type {
        EVM => zero(&bytes[..12]) && !zero(&bytes[12..]),
        RAW32 => !zero(&bytes),
        // Flags, tag, seven reserved bytes, account.
        TAGGED20 => {
            !zero(&bytes[12..]) && zero(&bytes[5..12]) && (bytes[0] == 1 || (bytes[0] == 0 && zero(&bytes[1..5])))
        }
        _ => false,
    }
}

#[cfg(test)]
mod test;
