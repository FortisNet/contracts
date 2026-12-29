//! Version 1 of the XFN bridge protocol, byte for byte as `InterledgerBridge` implements it on EVM chains.
//!
//! Everything validators sign and both sides hash is the Solidity ABI encoding of fixed-size fields: one 32-byte
//! big-endian word per field. `../../protocol/vectors.json`, computed by the EVM contract itself, is what this crate
//! is tested against. Amounts have 6 decimals, here as everywhere.

use anchor_lang::prelude::*;
use solana_keccak_hasher::hashv as keccak;
use solana_secp256k1_recover::secp256k1_recover;

/// Most XFN this deployment may have in circulation: 2 billion.
pub const MAX_SUPPLY: u64 = 2_000_000_000 * 1_000_000;
pub const DECIMALS: u8 = 6;
/// Wait between proposing a sensitive change and activating it.
pub const CONFIG_DELAY: u64 = 2 * 24 * 60 * 60;
/// How long a proposal that is ready may still be activated.
pub const PROPOSAL_WINDOW: u64 = 7 * 24 * 60 * 60;

/// Governance-assigned chain IDs start here; EIP-155 IDs are below. See `ChainTypes.sol`.
pub const FIRST_ASSIGNED_CHAIN_ID: u64 = 1 << 32;
pub const MAINNET_CHAIN_ID: u64 = FIRST_ASSIGNED_CHAIN_ID + 501;
pub const TESTNET_CHAIN_ID: u64 = (1 << 40) + MAINNET_CHAIN_ID;

/// Account layouts, as in `ChainTypes.sol`.
pub const UNREGISTERED: u8 = 0;
pub const EVM: u8 = 1;
pub const RAW32: u8 = 2;
pub const TAGGED20: u8 = 3;

/// The six fields of a transfer that are the same for every transfer in one direction.
pub struct Route {
    pub source_chain_id: u64,
    pub source_bridge: [u8; 32],
    pub source_token: [u8; 32],
    pub destination_chain_id: u64,
    pub destination_bridge: [u8; 32],
    pub destination_token: [u8; 32],
}

/// The other eight fields.
#[derive(AnchorSerialize, AnchorDeserialize, InitSpace, Clone, Debug, PartialEq, Eq)]
pub struct Transfer {
    /// A 256-bit number, big-endian. Some chains use more than 64 bits.
    pub nonce: [u8; 32],
    pub depositor: [u8; 32],
    pub recipient: [u8; 32],
    pub amount: u64,
    pub minimum_recipient_amount: u64,
    /// SHA-256 of the depositor's 32-byte secret.
    pub hashlock: [u8; 32],
    /// Unix seconds.
    pub refund_after: u64,
    pub burn_before: u64,
}

/// Where a finalized event happened. See "Receipts" in `../../protocol/README.md`.
#[derive(AnchorSerialize, AnchorDeserialize, Clone, Debug, PartialEq, Eq)]
pub struct Receipt {
    pub transaction_reference: [u8; 32],
    pub index: u32,
    pub block_number: u64,
    pub block_hash: [u8; 32],
}

impl Receipt {
    pub fn is_complete(&self) -> bool {
        self.transaction_reference != [0; 32] && self.block_hash != [0; 32] && self.block_number != 0
    }
}

/// The steps validators attest.
#[derive(AnchorSerialize, AnchorDeserialize, Clone, Copy, Debug, PartialEq, Eq)]
pub enum Stage {
    LockFinalized,
    RegistryFinalized,
    AuthorizeBurn,
    BurnFinalized,
    RefundFinalized,
}

impl Stage {
    pub fn name(self) -> &'static [u8] {
        match self {
            Stage::LockFinalized => b"LOCK_FINALIZED",
            Stage::RegistryFinalized => b"REGISTRY_FINALIZED",
            Stage::AuthorizeBurn => b"AUTHORIZE_BURN",
            Stage::BurnFinalized => b"BURN_FINALIZED",
            Stage::RefundFinalized => b"REFUND_FINALIZED",
        }
    }

    /// Whether group A and group B must sign. It depends only on the step, so a caller cannot ask for less.
    pub fn signers(self) -> (bool, bool) {
        match self {
            Stage::LockFinalized | Stage::RegistryFinalized => (true, false),
            Stage::AuthorizeBurn => (false, true),
            Stage::BurnFinalized | Stage::RefundFinalized => (true, true),
        }
    }
}

fn word(value: u64) -> [u8; 32] {
    let mut word = [0; 32];
    word[24..].copy_from_slice(&value.to_be_bytes());
    word
}

/// A number chosen by a sender on Solana, as the protocol's 256-bit nonce.
pub fn nonce(value: u64) -> [u8; 32] {
    word(value)
}

/// `InterledgerBridge.computeTransferId`.
pub fn transfer_id(route: &Route, t: &Transfer) -> [u8; 32] {
    keccak(&[
        &keccak(&[b"FNX_BRIDGE_TRANSFER_V1"]).to_bytes(),
        &word(route.source_chain_id),
        &route.source_bridge,
        &route.source_token,
        &word(route.destination_chain_id),
        &route.destination_bridge,
        &route.destination_token,
        &t.nonce,
        &t.depositor,
        &t.recipient,
        &word(t.amount),
        &word(t.minimum_recipient_amount),
        &t.hashlock,
        &word(t.refund_after),
        &word(t.burn_before),
    ])
    .to_bytes()
}

pub fn receipt_hash(r: &Receipt) -> [u8; 32] {
    keccak(&[&r.transaction_reference, &word(r.index.into()), &word(r.block_number), &r.block_hash]).to_bytes()
}

pub fn evidence_hash(r: &Receipt, supply_after_burn: u64) -> [u8; 32] {
    keccak(&[
        &r.transaction_reference,
        &word(r.index.into()),
        &word(r.block_number),
        &r.block_hash,
        &word(supply_after_burn),
    ])
    .to_bytes()
}

/// The EIP-712 digest validators sign. The domain names the bridge in `salt`, because it has no 20-byte address.
pub fn attestation_digest(
    chain_id: u64,
    bridge: &[u8; 32],
    stage: Stage,
    id: &[u8; 32],
    evidence: &[u8; 32],
    epoch: u64,
    valid_until: u64,
) -> [u8; 32] {
    let domain = keccak(&[
        &keccak(&[b"EIP712Domain(string name,string version,uint256 chainId,bytes32 salt)"]).to_bytes(),
        &keccak(&[b"FortisNet Interledger Bridge"]).to_bytes(),
        &keccak(&[b"1"]).to_bytes(),
        &word(chain_id),
        bridge,
    ]);
    let message = keccak(&[
        &keccak(&[
            b"Attestation(bytes32 stage,bytes32 transferId,bytes32 evidenceHash,uint256 validatorEpoch,uint64 validUntil)",
        ])
        .to_bytes(),
        &keccak(&[stage.name()]).to_bytes(),
        id,
        evidence,
        &word(epoch),
        &word(valid_until),
    ]);
    keccak(&[&[0x19, 0x01], domain.as_ref(), message.as_ref()]).to_bytes()
}

/// The Ethereum address that made `signature`, which is `r || s || v`, or `None` if it is malformed.
pub fn signer(digest: &[u8; 32], signature: &[u8; 65]) -> Option<[u8; 20]> {
    let recovery = signature[64].checked_sub(27).filter(|v| *v < 2)?;
    let key = secp256k1_recover(digest, recovery, &signature[..64]).ok()?;
    keccak(&[&key.to_bytes()]).to_bytes()[12..].try_into().ok()
}

pub fn sha256(parts: &[&[u8]]) -> [u8; 32] {
    solana_sha256_hasher::hashv(parts).to_bytes()
}

/// `ChainTypes.isValidParty`.
pub fn is_valid_party(party: &[u8; 32], chain_type: u8) -> bool {
    let zero = |range: &[u8]| range.iter().all(|b| *b == 0);
    match chain_type {
        EVM => zero(&party[..12]) && !zero(&party[12..]),
        RAW32 => !zero(party),
        // Flags, tag, seven reserved bytes, account.
        TAGGED20 => !zero(&party[12..]) && zero(&party[5..12]) && (party[0] == 1 || zero(&party[..5])),
        _ => false,
    }
}

/// The network's clock, in Unix seconds.
pub fn now() -> Result<u64> {
    Ok(Clock::get()?.unix_timestamp as u64)
}

#[cfg(test)]
mod test;
