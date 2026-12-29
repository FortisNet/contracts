//! Test support only. The SDK's own helper always names its asset `aaa`, while the controller insists on `XFN`.
use soroban_sdk::{testutils::Address as _, xdr, Address, Env, TryIntoVal};
use std::rc::Rc;

fn entry(env: &Env, key: xdr::LedgerKey, data: xdr::LedgerEntryData) {
    let entry = xdr::LedgerEntry { last_modified_ledger_seq: 0, data, ext: xdr::LedgerEntryExt::V0 };
    env.host().add_ledger_entry(&Rc::new(key), &Rc::new(entry), None).unwrap();
}

fn account_id(address: &Address) -> xdr::AccountId {
    match address.into() {
        xdr::ScAddress::Account(id) => id,
        _ => panic!("not an account"),
    }
}

/// An existing account without any trustline.
pub fn account(env: &Env, seed: u8) -> Address {
    let id = xdr::AccountId(xdr::PublicKey::PublicKeyTypeEd25519(xdr::Uint256([seed; 32])));
    entry(
        env,
        xdr::LedgerKey::Account(xdr::LedgerKeyAccount { account_id: id.clone() }),
        xdr::LedgerEntryData::Account(xdr::AccountEntry {
            account_id: id.clone(),
            balance: 1_000_000_000,
            seq_num: xdr::SequenceNumber(0),
            num_sub_entries: 0,
            inflation_dest: None,
            flags: 0,
            home_domain: Default::default(),
            thresholds: xdr::Thresholds([1; 4]),
            signers: Default::default(),
            ext: xdr::AccountEntryExt::V0,
        }),
    );
    xdr::ScAddress::Account(id).try_into_val(env).unwrap()
}

/// The asset `code` of a new issuer, whose contract is administered by the issuer, as on the network.
pub struct Asset {
    pub token: Address,
    pub issuer: Address,
    asset: xdr::AlphaNum4,
}

pub fn asset(env: &Env, code: &[u8; 4]) -> Asset {
    let issuer = account(env, 0xee);
    let asset = xdr::AlphaNum4 { asset_code: xdr::AssetCode4(*code), issuer: account_id(&issuer) };
    let token = env
        .host()
        .invoke_function(xdr::HostFunction::CreateContract(xdr::CreateContractArgs {
            contract_id_preimage: xdr::ContractIdPreimage::Asset(xdr::Asset::CreditAlphanum4(asset.clone())),
            executable: xdr::ContractExecutable::StellarAsset,
        }))
        .unwrap();
    Asset { token: token.try_into_val(env).unwrap(), issuer, asset }
}

impl Asset {
    /// Lets `holder` hold up to `limit` base units.
    pub fn trust(&self, env: &Env, holder: &Address, limit: i64) {
        let asset = xdr::TrustLineAsset::CreditAlphanum4(self.asset.clone());
        let account_id = account_id(holder);
        entry(
            env,
            xdr::LedgerKey::Trustline(xdr::LedgerKeyTrustLine { account_id: account_id.clone(), asset: asset.clone() }),
            xdr::LedgerEntryData::Trustline(xdr::TrustLineEntry {
                account_id,
                asset,
                balance: 0,
                limit,
                flags: xdr::TrustLineFlags::AuthorizedFlag as u32,
                ext: xdr::TrustLineEntryExt::V0,
            }),
        );
    }

    /// An existing account that can hold any amount.
    pub fn holder(&self, env: &Env, seed: u8) -> Address {
        let holder = account(env, seed);
        self.trust(env, &holder, i64::MAX);
        holder
    }
}

/// A contract address with nothing behind it.
pub fn contract(env: &Env) -> Address {
    Address::generate(env)
}
