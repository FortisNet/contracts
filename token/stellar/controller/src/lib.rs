//! Controls XFN on Stellar.
//!
//! XFN is a classic Stellar asset, so every wallet and the built-in exchange support it. The issuer account hands
//! the asset's contract (SAC) to this controller and is then locked for good, which leaves this code as the only
//! way to create XFN. The rules are those of `FortisNetToken` on EVM chains: one genesis mint, then only the
//! appointed bridge can mint, sensitive changes wait two days, and one source burn is minted once.
//!
//! The controller cannot be upgraded, and has no way to pass on or use any other power the asset contract gives
//! its administrator. With the issuer's authorization and clawback flags unset, nobody can freeze or take XFN.
//!
//! Amounts are in protocol units (6 decimals); see `xfn-protocol`.
#![no_std]

use protocol::{
    CONFIG_DELAY, FIRST_ASSIGNED_CHAIN_ID, MAX_SUPPLY, PROPOSAL_WINDOW, STELLAR_UNITS, TAGGED20, UNREGISTERED,
};
use soroban_sdk::{
    contract, contracterror, contractevent, contractimpl, contracttype, panic_with_error, token, Address, Bytes,
    BytesN, Env, String, Vec,
};

/// Highest bridge fee: 2%.
pub const MAX_FEE_BPS: u32 = 200;
/// Largest single bridge mint until governance changes it: 1,000,000 XFN.
pub const DEFAULT_MAX_BRIDGE_MINT: u128 = 1_000_000 * 1_000_000;

#[contracterror]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u32)]
pub enum Error {
    InvalidToken = 1,
    NotTokenAdmin = 2,
    CapExceeded = 3,
    GenesisAlreadyMinted = 4,
    InvalidAmount = 5,
    InvalidRecipient = 6,
    InvalidEvidence = 7,
    BridgePaused = 8,
    AmountAboveLimit = 9,
    ChainNotRegistered = 10,
    ChainAlreadyRegistered = 11,
    InvalidChain = 12,
    TransferAlreadyMinted = 13,
    SourceBurnAlreadyMinted = 14,
    MinimumNotMet = 15,
    FeeTooHigh = 16,
    TreasuryRequired = 17,
    NoBridgeMinter = 18,
    NoSuchProposal = 19,
    ProposalNotReady = 20,
    ProposalExpired = 21,
    NotAuthorizedRole = 22,
    InvalidProposal = 23,
    /// A higher bridge fee is announced two days ahead with a proposal.
    FeeRaiseNeedsProposal = 24,
}

/// A change that must be announced two days before it takes effect.
#[contracttype]
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum Proposal {
    /// Hand the administration over. The new administrator activates it, which proves it can sign.
    Admin(Address),
    /// The contract that may mint and burn for the bridge.
    BridgeMinter(Address),
    /// A higher limit for one bridge mint.
    MaxBridgeMint(u128),
    /// Register a counterpart chain with its account layout. Permanent.
    Chain(u64, u32),
    /// A higher bridge fee, in basis points. Transfers on their way get two days to finish at the old fee.
    BridgeFee(u32),
}

/// One proposal of each kind can wait at a time, and one for each chain.
#[contracttype]
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum Slot {
    Admin,
    BridgeMinter,
    MaxBridgeMint,
    Chain(u64),
    BridgeFee,
}

#[contracttype]
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Pending {
    pub proposal: Proposal,
    pub ready_at: u64,
}

#[contracttype]
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Config {
    pub admin: Address,
    /// May pause the bridge and cancel proposals. Can never unpause or change anything.
    pub pauser: Address,
    pub token: Address,
    /// The account that issues the asset. It is locked, and XFN sent to it is destroyed, so it is never a recipient.
    pub issuer: Address,
    pub genesis_recipient: Address,
    /// Zero once the genesis supply is minted.
    pub pending_genesis: u128,
    /// Minted minus burned through this contract. XFN that holders burn themselves is not subtracted, so the
    /// supply in circulation is never above this number.
    pub supply: u128,
    pub bridge_minter: Option<Address>,
    pub max_bridge_mint: u128,
    pub treasury: Option<Address>,
    pub bridge_fee_bps: u32,
    pub paused: bool,
}

#[contracttype]
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct MintRecord {
    pub source_chain_id: u64,
    pub source_burn_reference: BytesN<32>,
    pub source_burn_index: u32,
    pub recipient: Address,
    pub gross_amount: u128,
    pub recipient_amount: u128,
}

#[contracttype]
enum Key {
    Config,
    Pending(Slot),
    /// Every slot that may hold a proposal, so a handover can clear them all.
    Slots,
    Chain(u64),
    /// Mint record by transfer ID.
    Mint(BytesN<32>),
    /// Transfer ID by source burn.
    Burn(BytesN<32>),
}

#[contractevent]
pub struct GenesisMint {
    #[topic]
    pub recipient: Address,
    pub amount: u128,
}
#[contractevent]
pub struct BridgeMint {
    #[topic]
    pub transfer_id: BytesN<32>,
    #[topic]
    pub source_chain_id: u64,
    #[topic]
    pub recipient: Address,
    pub source_burn_reference: BytesN<32>,
    pub source_burn_index: u32,
    pub gross_amount: u128,
    pub recipient_amount: u128,
}
#[contractevent]
pub struct BridgeBurn {
    #[topic]
    pub transfer_id: BytesN<32>,
    #[topic]
    pub destination_chain_id: u64,
    pub amount: u128,
}
#[contractevent]
pub struct Proposed {
    #[topic]
    pub slot: Slot,
    pub proposal: Proposal,
    pub ready_at: u64,
}
#[contractevent]
pub struct ProposalCancelled {
    #[topic]
    pub slot: Slot,
}
#[contractevent]
pub struct Activated {
    #[topic]
    pub slot: Slot,
    pub proposal: Proposal,
}
/// The whole configuration after an immediate change by the administrator or the pauser.
#[contractevent]
pub struct ConfigChanged {
    pub config: Config,
}

#[contract]
pub struct Controller;

#[contractimpl]
impl Controller {
    /// `token` is the asset contract of XFN. `genesis_supply` is permanent and goes to `admin` in `mint_genesis`.
    /// `admin` should be a multisig account or a governance contract.
    pub fn __constructor(env: Env, admin: Address, token: Address, genesis_supply: u128) {
        let asset = token::StellarAssetClient::new(&env, &token);
        if asset.symbol() != String::from_str(&env, "XFN") || asset.decimals() != 7 {
            panic_with_error!(&env, Error::InvalidToken);
        }
        let issuer = issuer_of(&env, &asset.name());
        if genesis_supply > MAX_SUPPLY {
            panic_with_error!(&env, Error::CapExceeded);
        }
        save(
            &env,
            &Config {
                pauser: admin.clone(),
                genesis_recipient: admin.clone(),
                admin,
                token,
                issuer,
                pending_genesis: genesis_supply,
                supply: 0,
                bridge_minter: None,
                max_bridge_mint: DEFAULT_MAX_BRIDGE_MINT,
                treasury: None,
                bridge_fee_bps: 0,
                paused: false,
            },
        );
    }

    /// Mint the genesis supply to the administrator named at deployment. Works once. Anyone may call it, since
    /// neither the amount nor the recipient can be changed. The recipient needs a trustline first.
    pub fn mint_genesis(env: Env) {
        let mut config = load(&env);
        let amount = config.pending_genesis;
        if amount == 0 {
            panic_with_error!(&env, Error::GenesisAlreadyMinted);
        }
        if token::StellarAssetClient::new(&env, &config.token).admin() != env.current_contract_address() {
            panic_with_error!(&env, Error::NotTokenAdmin);
        }
        config.pending_genesis = 0;
        increase_supply(&env, &mut config, amount);
        save(&env, &config);
        mint(&env, &config.token, &config.genesis_recipient, amount);
        GenesisMint { recipient: config.genesis_recipient, amount }.publish(&env);
    }

    // ------------------------------------------------------------ bridge

    /// Mint XFN that was burned on another chain. Bridge only. Returns what the recipient and the treasury got.
    #[allow(clippy::too_many_arguments)]
    pub fn mint_for_bridge(
        env: Env,
        transfer_id: BytesN<32>,
        source_chain_id: u64,
        source_burn_reference: BytesN<32>,
        source_burn_index: u32,
        recipient: Address,
        gross_amount: u128,
        minimum_recipient_amount: u128,
    ) -> (u128, u128) {
        let mut config = load(&env);
        require_minter(&env, &config);
        if config.paused {
            panic_with_error!(&env, Error::BridgePaused);
        }
        if gross_amount == 0 {
            panic_with_error!(&env, Error::InvalidAmount);
        }
        if gross_amount > config.max_bridge_mint {
            panic_with_error!(&env, Error::AmountAboveLimit);
        }
        if never_a_recipient(&env, &config, &recipient) {
            panic_with_error!(&env, Error::InvalidRecipient);
        }
        let zero = BytesN::from_array(&env, &[0; 32]);
        if transfer_id == zero || source_burn_reference == zero {
            panic_with_error!(&env, Error::InvalidEvidence);
        }
        if chain_type(&env, source_chain_id) == UNREGISTERED {
            panic_with_error!(&env, Error::ChainNotRegistered);
        }
        let (mint_key, burn_key) = (
            Key::Mint(transfer_id.clone()),
            Key::Burn(source_burn_id(&env, source_chain_id, &source_burn_reference, source_burn_index)),
        );
        let records = env.storage().persistent();
        if records.has(&mint_key) {
            panic_with_error!(&env, Error::TransferAlreadyMinted);
        }
        if records.has(&burn_key) {
            panic_with_error!(&env, Error::SourceBurnAlreadyMinted);
        }

        // The treasury pays no fee to itself. A non-zero fee always comes with a treasury.
        let fee = match &config.treasury {
            Some(treasury) if *treasury != recipient => gross_amount * u128::from(config.bridge_fee_bps) / 10_000,
            _ => 0,
        };
        let recipient_amount = gross_amount - fee;
        if recipient_amount < minimum_recipient_amount {
            panic_with_error!(&env, Error::MinimumNotMet);
        }

        keep(
            &env,
            &mint_key,
            &MintRecord {
                source_chain_id,
                source_burn_reference: source_burn_reference.clone(),
                source_burn_index,
                recipient: recipient.clone(),
                gross_amount,
                recipient_amount,
            },
        );
        keep(&env, &burn_key, &transfer_id);
        increase_supply(&env, &mut config, gross_amount);
        save(&env, &config);

        mint(&env, &config.token, &recipient, recipient_amount);
        if let (Some(treasury), true) = (&config.treasury, fee > 0) {
            mint(&env, &config.token, treasury, fee);
        }
        BridgeMint {
            transfer_id,
            source_chain_id,
            recipient,
            source_burn_reference,
            source_burn_index,
            gross_amount,
            recipient_amount,
        }
        .publish(&env);
        (recipient_amount, fee)
    }

    /// Burn XFN that the bridge moved into this contract, for a transfer to another chain. Bridge only.
    pub fn burn_for_bridge(env: Env, transfer_id: BytesN<32>, destination_chain_id: u64, amount: u128) {
        let mut config = load(&env);
        require_minter(&env, &config);
        if amount == 0 {
            panic_with_error!(&env, Error::InvalidAmount);
        }
        if chain_type(&env, destination_chain_id) == UNREGISTERED {
            panic_with_error!(&env, Error::ChainNotRegistered);
        }
        // Cannot underflow: XFN only exists after passing `increase_supply`.
        config.supply -= amount;
        save(&env, &config);
        token::TokenClient::new(&env, &config.token).burn(&env.current_contract_address(), &stellar_amount(amount));
        BridgeBurn { transfer_id, destination_chain_id, amount }.publish(&env);
    }

    // ------------------------------------------------------------ governance

    /// Announce a sensitive change. Administrator only. Replaces a waiting proposal of the same kind.
    pub fn propose(env: Env, proposal: Proposal) {
        let config = load(&env);
        config.admin.require_auth();
        let slot = match &proposal {
            Proposal::Admin(admin) => {
                if *admin == config.admin || Some(admin) == config.bridge_minter.as_ref() {
                    panic_with_error!(&env, Error::InvalidProposal);
                }
                Slot::Admin
            }
            Proposal::BridgeMinter(minter) => {
                if *minter == config.admin
                    || Some(minter) == config.bridge_minter.as_ref()
                    || !is_contract(minter)
                    || *minter == env.current_contract_address()
                {
                    panic_with_error!(&env, Error::InvalidProposal);
                }
                Slot::BridgeMinter
            }
            Proposal::MaxBridgeMint(limit) => {
                if *limit <= config.max_bridge_mint || *limit > MAX_SUPPLY {
                    panic_with_error!(&env, Error::InvalidProposal);
                }
                Slot::MaxBridgeMint
            }
            Proposal::Chain(id, kind) => {
                // IDs from 2^32 up are assigned by governance; which one is Stellar's own is the bridge's business.
                if *id == 0
                    || *kind == UNREGISTERED
                    || *kind > TAGGED20
                    || (*id >= FIRST_ASSIGNED_CHAIN_ID) == (*kind == protocol::EVM)
                {
                    panic_with_error!(&env, Error::InvalidChain);
                }
                if chain_type(&env, *id) != UNREGISTERED {
                    panic_with_error!(&env, Error::ChainAlreadyRegistered);
                }
                Slot::Chain(*id)
            }
            Proposal::BridgeFee(fee_bps) => {
                if *fee_bps > MAX_FEE_BPS {
                    panic_with_error!(&env, Error::FeeTooHigh);
                }
                if *fee_bps <= config.bridge_fee_bps {
                    panic_with_error!(&env, Error::InvalidProposal);
                }
                if config.treasury.is_none() {
                    panic_with_error!(&env, Error::TreasuryRequired);
                }
                Slot::BridgeFee
            }
        };
        let ready_at = env.ledger().timestamp() + CONFIG_DELAY;
        keep(&env, &Key::Pending(slot.clone()), &Pending { proposal: proposal.clone(), ready_at });
        let mut slots = slots(&env);
        if !slots.contains(&slot) {
            slots.push_back(slot.clone());
            env.storage().instance().set(&Key::Slots, &slots);
        }
        Proposed { slot, proposal, ready_at }.publish(&env);
    }

    /// Withdraw a waiting proposal. Administrator or pauser: cancelling only takes away something that was
    /// never granted. A handover is the administrator's alone to withdraw, or a pauser could keep the
    /// administration where it is.
    pub fn cancel(env: Env, caller: Address, slot: Slot) {
        let config = load(&env);
        require_admin_or_pauser(&env, &config, &caller);
        if slot == Slot::Admin && caller != config.admin {
            panic_with_error!(&env, Error::NotAuthorizedRole);
        }
        take_pending(&env, &slot);
        ProposalCancelled { slot }.publish(&env);
    }

    /// Carry out a proposal between two and nine days after it was made. Anyone may call it, except that a new
    /// administrator has to accept in person.
    pub fn activate(env: Env, slot: Slot) {
        let Pending { proposal, ready_at } = take_pending(&env, &slot);
        let now = env.ledger().timestamp();
        if now < ready_at {
            panic_with_error!(&env, Error::ProposalNotReady);
        }
        if now > ready_at + PROPOSAL_WINDOW {
            panic_with_error!(&env, Error::ProposalExpired);
        }
        let mut config = load(&env);
        match proposal.clone() {
            Proposal::Admin(admin) => {
                admin.require_auth();
                if Some(&admin) == config.bridge_minter.as_ref() {
                    panic_with_error!(&env, Error::InvalidProposal);
                }
                // The old administrator keeps nothing: not the pause role, nor changes it had announced.
                if config.pauser == config.admin {
                    config.pauser = admin.clone();
                }
                config.admin = admin;
                for slot in slots(&env) {
                    env.storage().persistent().remove(&Key::Pending(slot));
                }
                env.storage().instance().set(&Key::Slots, &Vec::<Slot>::new(&env));
            }
            Proposal::BridgeMinter(minter) => {
                if minter == config.admin {
                    panic_with_error!(&env, Error::InvalidProposal);
                }
                config.bridge_minter = Some(minter);
            }
            Proposal::MaxBridgeMint(limit) => config.max_bridge_mint = limit,
            Proposal::Chain(id, kind) => keep(&env, &Key::Chain(id), &kind),
            Proposal::BridgeFee(fee_bps) => {
                // The treasury may have been taken away since the proposal.
                if config.treasury.is_none() {
                    panic_with_error!(&env, Error::TreasuryRequired);
                }
                config.bridge_fee_bps = fee_bps;
            }
        }
        save(&env, &config);
        Activated { slot, proposal }.publish(&env);
    }

    /// Lower the limit for one bridge mint at once. Raising it takes a proposal, and one that is waiting is
    /// withdrawn. Administrator only.
    pub fn lower_max_bridge_mint(env: Env, limit: u128) {
        change(&env, |config| {
            if limit == 0 || limit >= config.max_bridge_mint {
                panic_with_error!(&env, Error::InvalidAmount);
            }
            config.max_bridge_mint = limit;
            withdraw(&env, Slot::MaxBridgeMint);
        });
    }

    /// Stop the bridge from minting and burning at once. A proposal for another bridge is withdrawn.
    /// Administrator only.
    pub fn clear_bridge_minter(env: Env) {
        change(&env, |config| {
            if config.bridge_minter.take().is_none() {
                panic_with_error!(&env, Error::NoBridgeMinter);
            }
            withdraw(&env, Slot::BridgeMinter);
        });
    }

    /// Lower the fee on bridge mints, in basis points, or keep it, and name who receives it. Administrator only.
    /// A higher fee takes a proposal, `Proposal::BridgeFee`, so that it is known two days ahead; one that is
    /// waiting is withdrawn when the fee is lowered or the treasury is taken away. The treasury must have a
    /// trustline whenever the fee is not zero, or bridge mints fail until this is called again.
    pub fn set_bridge_fee(env: Env, fee_bps: u32, treasury: Option<Address>) {
        change(&env, |config| {
            if fee_bps > MAX_FEE_BPS {
                panic_with_error!(&env, Error::FeeTooHigh);
            }
            if fee_bps > config.bridge_fee_bps {
                panic_with_error!(&env, Error::FeeRaiseNeedsProposal);
            }
            if fee_bps > 0 && treasury.is_none() {
                panic_with_error!(&env, Error::TreasuryRequired);
            }
            if treasury.as_ref().is_some_and(|treasury| never_a_recipient(&env, config, treasury)) {
                panic_with_error!(&env, Error::InvalidRecipient);
            }
            // Stepping back from a fee, or from having one at all, is not followed by a raise announced before.
            if fee_bps < config.bridge_fee_bps || treasury.is_none() {
                withdraw(&env, Slot::BridgeFee);
            }
            config.bridge_fee_bps = fee_bps;
            config.treasury = treasury.clone();
        });
    }

    /// Appoint who else may pause the bridge and cancel proposals. Administrator only.
    pub fn set_pauser(env: Env, pauser: Address) {
        change(&env, |config| config.pauser = pauser.clone());
    }

    /// Stop bridge mints. Administrator or pauser.
    pub fn pause(env: Env, caller: Address) {
        let mut config = load(&env);
        require_admin_or_pauser(&env, &config, &caller);
        config.paused = true;
        save(&env, &config);
        ConfigChanged { config }.publish(&env);
    }

    /// Allow bridge mints again. Administrator only.
    pub fn unpause(env: Env) {
        change(&env, |config| config.paused = false);
    }

    /// Send out an asset that somebody transferred to this contract by mistake. Administrator only. The contract
    /// holds nothing of its own: the bridge's XFN passes through within one transaction.
    pub fn recover(env: Env, asset: Address, recipient: Address, amount: i128) {
        load(&env).admin.require_auth();
        token::TokenClient::new(&env, &asset).transfer(&env.current_contract_address(), &recipient, &amount);
    }

    // ------------------------------------------------------------ views

    pub fn config(env: Env) -> Config {
        load(&env)
    }
    pub fn token(env: Env) -> Address {
        load(&env).token
    }
    pub fn supply(env: Env) -> u128 {
        load(&env).supply
    }
    /// Account layout of a registered chain; zero if it is not registered.
    pub fn chain_type(env: Env, chain_id: u64) -> u32 {
        chain_type(&env, chain_id)
    }
    /// The most `bridge` could mint in one transfer as things stand, or zero if it could mint nothing: it is not
    /// the appointed bridge, mints are paused, or a fee is set whose treasury cannot hold XFN. A bridge asks
    /// this before it lets a transfer be burned on the other chain, where it could no longer be refunded.
    pub fn mintable_by(env: Env, bridge: Address) -> u128 {
        let config = load(&env);
        let fee_payable = match &config.treasury {
            Some(treasury) => holds_xfn(&env, &config, treasury),
            None => true,
        };
        if config.paused || config.bridge_minter != Some(bridge) || (config.bridge_fee_bps > 0 && !fee_payable) {
            return 0;
        }
        config.max_bridge_mint
    }
    /// Whether a bridge mint to `recipient` can be delivered: an account needs a trustline to XFN, and the
    /// controller, the asset contract and the issuer are never recipients. A trustline whose limit is too low is
    /// not seen here; such a mint fails and can be repeated once the limit is raised.
    pub fn can_receive(env: Env, recipient: Address) -> bool {
        let config = load(&env);
        !never_a_recipient(&env, &config, &recipient) && holds_xfn(&env, &config, &recipient)
    }
    pub fn pending(env: Env, slot: Slot) -> Option<Pending> {
        env.storage().persistent().get(&Key::Pending(slot))
    }
    pub fn mint_record(env: Env, transfer_id: BytesN<32>) -> Option<MintRecord> {
        env.storage().persistent().get(&Key::Mint(transfer_id))
    }
}

// ---------------------------------------------------------------- storage

fn load(env: &Env) -> Config {
    // Every use of the contract renews its lease on ledger storage. If it ever lapses, the network restores the
    // entry when it is next used; storage of this kind is archived, never deleted.
    let ttl = env.storage().max_ttl();
    env.storage().instance().extend_ttl(ttl / 2, ttl);
    env.storage().instance().get(&Key::Config).unwrap()
}

fn save(env: &Env, config: &Config) {
    env.storage().instance().set(&Key::Config, config);
}

fn keep<T: soroban_sdk::IntoVal<Env, soroban_sdk::Val>>(env: &Env, key: &Key, value: &T) {
    let ttl = env.storage().max_ttl();
    env.storage().persistent().set(key, value);
    env.storage().persistent().extend_ttl(key, ttl, ttl);
}

fn chain_type(env: &Env, chain_id: u64) -> u32 {
    env.storage().persistent().get(&Key::Chain(chain_id)).unwrap_or(UNREGISTERED)
}

fn slots(env: &Env) -> Vec<Slot> {
    env.storage().instance().get(&Key::Slots).unwrap_or(Vec::new(env))
}

/// Withdraws the proposal that waits in `slot`, if one does. What an immediate change takes away is not given
/// back by a proposal that was made before it.
fn withdraw(env: &Env, slot: Slot) {
    if env.storage().persistent().has(&Key::Pending(slot.clone())) {
        take_pending(env, &slot);
        ProposalCancelled { slot }.publish(env);
    }
}

fn take_pending(env: &Env, slot: &Slot) -> Pending {
    let key = Key::Pending(slot.clone());
    let Some(pending) = env.storage().persistent().get(&key) else {
        panic_with_error!(env, Error::NoSuchProposal);
    };
    env.storage().persistent().remove(&key);
    let mut slots = slots(env);
    if let Some(i) = slots.first_index_of(slot) {
        slots.remove(i);
        env.storage().instance().set(&Key::Slots, &slots);
    }
    pending
}

// ---------------------------------------------------------------- checks

/// Runs an immediate change by the administrator.
fn change(env: &Env, apply: impl FnOnce(&mut Config)) {
    let mut config = load(env);
    config.admin.require_auth();
    apply(&mut config);
    save(env, &config);
    ConfigChanged { config }.publish(env);
}

fn require_admin_or_pauser(env: &Env, config: &Config, caller: &Address) {
    if *caller != config.admin && *caller != config.pauser {
        panic_with_error!(env, Error::NotAuthorizedRole);
    }
    caller.require_auth();
}

fn require_minter(env: &Env, config: &Config) {
    match &config.bridge_minter {
        Some(minter) => minter.require_auth(),
        None => panic_with_error!(env, Error::NoBridgeMinter),
    }
}

/// The controller and the asset contract have no use for XFN, and the issuer destroys what it receives.
fn never_a_recipient(env: &Env, config: &Config, address: &Address) -> bool {
    *address == env.current_contract_address() || *address == config.token || *address == config.issuer
}

/// Whether `holder` can hold XFN. The asset contract has no balance to report for an account without a
/// trustline. This only reads: trying a mint and undoing it would tell more, but makes nodes underestimate the
/// transaction and then reject it.
fn holds_xfn(env: &Env, config: &Config, holder: &Address) -> bool {
    matches!(token::TokenClient::new(env, &config.token).try_balance(holder), Ok(Ok(_)))
}

/// The issuer of a classic asset, from the name its contract reports: `XFN:G...`.
fn issuer_of(env: &Env, name: &String) -> Address {
    let mut text = [0u8; 60];
    if name.len() != 60 {
        panic_with_error!(env, Error::InvalidToken);
    }
    name.copy_into_slice(&mut text);
    match core::str::from_utf8(&text[4..]) {
        Ok(issuer) if text.starts_with(b"XFN:") => Address::from_str(env, issuer),
        _ => panic_with_error!(env, Error::InvalidToken),
    }
}

/// An account as minter would put the power to mint in one key.
fn is_contract(address: &Address) -> bool {
    matches!(
        soroban_sdk::address_payload::AddressPayload::from_address(address),
        Some(soroban_sdk::address_payload::AddressPayload::ContractIdHash(_))
    )
}

fn increase_supply(env: &Env, config: &mut Config, amount: u128) {
    if amount > MAX_SUPPLY - config.supply {
        panic_with_error!(env, Error::CapExceeded);
    }
    config.supply += amount;
}

/// `FortisNetToken.computeSourceBurnId` identifies a burn by the same three values.
fn source_burn_id(env: &Env, chain_id: u64, reference: &BytesN<32>, index: u32) -> BytesN<32> {
    let mut data = Bytes::from_array(env, &chain_id.to_be_bytes());
    data.append(reference.as_ref());
    data.extend_from_array(&index.to_be_bytes());
    env.crypto().sha256(&data).to_bytes()
}

/// Protocol units to Stellar base units. Callers have checked `amount` against `MAX_SUPPLY`, so it fits.
fn stellar_amount(amount: u128) -> i128 {
    (amount * STELLAR_UNITS) as i128
}

fn mint(env: &Env, token: &Address, to: &Address, amount: u128) {
    token::StellarAssetClient::new(env, token).mint(to, &stellar_amount(amount));
}

#[cfg(test)]
mod test;
