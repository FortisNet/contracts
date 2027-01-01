//! Moves XFN between Stellar and one other chain. The Stellar side of `InterledgerBridge`, with the same transfer
//! IDs, certificates and state machine, so it pairs with the unmodified contract on an EVM chain.
//!
//! Sending from Stellar: `lock` → `mark_processing` → `burn`, or `refund` if it does not complete.
//! Receiving on Stellar: `register` → `mint`, or `cancel_registration` if the source refunded.
//! A bridge that replaces another also mints what was burned for that one: `mint_inherited`.
//!
//! Two separate validator groups attest what happened on the other chain. Group A alone can move a transfer
//! forward, but nothing is minted without a quorum of both.
//!
//! What differs from the EVM bridge:
//! - Validators sign for this contract under an EIP-712 domain with `salt` in place of `verifyingContract`.
//! - `register` refuses what the controller would not mint now: a recipient without an XFN trustline, an amount
//!   above the limit for one mint, and any transfer while mints are paused or this bridge is not the appointed
//!   one. That is the last step before the source burn, so the sender is refunded instead of the XFN being
//!   stranded.
//! - Recipients are accounts (`G...`), never contracts. There is no memo, so an exchange's shared deposit account
//!   must not be used as a recipient.
//!
//! Amounts are in protocol units (6 decimals); see `xfn-protocol`.
#![no_std]

use protocol::{
    attestation_digest, evidence_hash, is_valid_party, nonce, party, receipt_hash, recipient_account, signer,
    transfer_id, BurnEvidence, Certificate, ControllerClient, Receipt, Stage, Transfer, CONFIG_DELAY,
    FIRST_ASSIGNED_CHAIN_ID, MAX_SUPPLY, PROPOSAL_WINDOW, RAW32, STELLAR_UNITS,
};
use soroban_sdk::{
    contract, contracterror, contractevent, contractimpl, contracttype, panic_with_error, token, Address, BytesN, Env,
    IntoVal, Val, Vec,
};

/// Fits Stellar's limits on one transaction with room to spare, and exceeds any set planned for the protocol.
pub const MAX_VALIDATORS_PER_GROUP: u32 = 16;

#[contracterror]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u32)]
pub enum Error {
    InvalidConfiguration = 1,
    NotPaired = 2,
    InvalidTransfer = 3,
    InvalidAmount = 4,
    InvalidParty = 5,
    InvalidDeadline = 6,
    InvalidState = 7,
    InvalidReceipt = 8,
    InvalidCertificate = 9,
    InvalidSignature = 10,
    InvalidPreimage = 11,
    RecipientCannotReceive = 12,
    NoSuchProposal = 13,
    ProposalNotReady = 14,
    ProposalExpired = 15,
    NotAuthorizedRole = 16,
    /// The controller would mint nothing for this bridge now.
    MintingClosed = 17,
}

/// Validators by Ethereum address, because certificates carry the same signatures as on EVM chains.
#[contracttype]
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Validators {
    pub group_a: Vec<BytesN<20>>,
    pub group_b: Vec<BytesN<20>>,
    pub quorum_a: u32,
    pub quorum_b: u32,
}

#[contracttype]
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum Proposal {
    /// Hand the administration over. The new administrator activates it in person.
    Admin(Address),
    /// Replace both validator groups. Certificates of the old groups stop working.
    Validators(Validators),
}

#[contracttype]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Slot {
    Admin,
    Validators,
}

#[contracttype]
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Pending {
    pub proposal: Proposal,
    pub ready_at: u64,
}

#[contracttype]
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Counterpart {
    pub bridge: BytesN<32>,
    pub token: BytesN<32>,
    /// Account layout of the other chain, from the controller's registry.
    pub chain_type: u32,
}

/// The bridge that this one replaces, and the bridge on the paired chain that one was paired with. Permanent. The
/// controller lets one bridge mint, so this bridge mints what was burned for the one it replaced; see
/// `mint_inherited`.
#[contracttype]
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Predecessor {
    pub bridge: BytesN<32>,
    pub counterpart: BytesN<32>,
}

#[contracttype]
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Config {
    pub admin: Address,
    /// May only cancel proposals.
    pub guardian: Address,
    pub controller: Address,
    pub token: Address,
    /// The governance-assigned ID of this Stellar network.
    pub local_chain_id: u64,
    pub counterpart_chain_id: u64,
    pub validators: Validators,
    pub epoch: u64,
    pub nonce: u64,
    pub total_locked: u128,
    pub total_burned: u128,
    pub total_minted: u128,
    pub total_refunded: u128,
    /// Minted for transfers that were addressed to the predecessor; not part of `total_minted`.
    pub total_inherited: u128,
}

#[contracttype]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum DepositStatus {
    Locked,
    Processing,
    Burned,
    Refunded,
}

/// A transfer leaving Stellar.
#[contracttype]
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Deposit {
    pub status: DepositStatus,
    pub transfer: Transfer,
    /// Where a refund goes. `transfer.depositor` holds the same address without its type.
    pub depositor: Address,
    pub registry_receipt_hash: Option<BytesN<32>>,
}

/// State of a transfer arriving on Stellar.
#[contracttype]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RegistryStatus {
    AwaitingBurn,
    Minted,
    Cancelled,
}

#[contracttype]
enum Key {
    Config,
    /// Absent until the bridge is paired.
    Counterpart,
    /// Absent unless the bridge replaces another.
    Predecessor,
    Pending(Slot),
    Deposit(BytesN<32>),
    Registry(BytesN<32>),
}

#[contractevent]
pub struct Locked {
    #[topic]
    pub transfer_id: BytesN<32>,
    pub transfer: Transfer,
}
#[contractevent]
pub struct Registered {
    #[topic]
    pub transfer_id: BytesN<32>,
    pub lock_receipt: Receipt,
}
#[contractevent]
pub struct Processing {
    #[topic]
    pub transfer_id: BytesN<32>,
    pub registry_receipt: Receipt,
}
#[contractevent]
pub struct Burned {
    #[topic]
    pub transfer_id: BytesN<32>,
    pub amount: u128,
    pub supply_after_burn: u128,
}
#[contractevent]
pub struct Minted {
    #[topic]
    pub transfer_id: BytesN<32>,
    #[topic]
    pub recipient: Address,
    pub gross_amount: u128,
    pub recipient_amount: u128,
    pub fee_amount: u128,
    pub evidence: BurnEvidence,
}
#[contractevent]
pub struct Inherited {
    #[topic]
    pub transfer_id: BytesN<32>,
    #[topic]
    pub recipient: Address,
    pub gross_amount: u128,
    pub recipient_amount: u128,
    pub fee_amount: u128,
    pub evidence: BurnEvidence,
}
#[contractevent]
pub struct Refunded {
    #[topic]
    pub transfer_id: BytesN<32>,
    #[topic]
    pub depositor: Address,
    pub amount: u128,
}
#[contractevent]
pub struct RegistrationCancelled {
    #[topic]
    pub transfer_id: BytesN<32>,
    pub refund_receipt: Receipt,
}
#[contractevent]
pub struct Paired {
    pub counterpart: Counterpart,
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

#[contract]
pub struct Bridge;

#[contractimpl]
impl Bridge {
    /// `controller` is the XFN controller, not the token. Both chain IDs are permanent, and so is `validators`
    /// until a proposal changes it. `predecessor` is the bridge that this one replaces, if any.
    pub fn __constructor(
        env: Env,
        admin: Address,
        controller: Address,
        local_chain_id: u64,
        counterpart_chain_id: u64,
        validators: Validators,
        predecessor: Option<Predecessor>,
    ) {
        // EIP-155 IDs belong to EVM chains.
        if local_chain_id < FIRST_ASSIGNED_CHAIN_ID
            || counterpart_chain_id == 0
            || counterpart_chain_id == local_chain_id
        {
            panic_with_error!(&env, Error::InvalidConfiguration);
        }
        check_validators(&env, &validators);
        let token = ControllerClient::new(&env, &controller).token();
        // A bridge cannot replace itself or the token.
        if let Some(replaced) = &predecessor {
            if !is_valid_party(&replaced.bridge, RAW32)
                || is_zero(&replaced.counterpart)
                || replaced.bridge == party(&env.current_contract_address())
                || replaced.bridge == party(&token)
            {
                panic_with_error!(&env, Error::InvalidConfiguration);
            }
            env.storage().instance().set(&Key::Predecessor, replaced);
        }
        save(
            &env,
            &Config {
                guardian: admin.clone(),
                admin,
                controller,
                token,
                local_chain_id,
                counterpart_chain_id,
                validators,
                epoch: 1,
                nonce: 0,
                total_locked: 0,
                total_burned: 0,
                total_minted: 0,
                total_refunded: 0,
                total_inherited: 0,
            },
        );
    }

    /// Pair with the bridge and token on the other chain. Once, for good. Administrator only. The controller must
    /// have registered that chain. Remote addresses cannot be checked from here, so check them before calling.
    pub fn set_counterpart(env: Env, bridge: BytesN<32>, token: BytesN<32>) {
        let config = load(&env);
        config.admin.require_auth();
        // An unregistered chain has type zero, for which no party is valid.
        let chain_type = ControllerClient::new(&env, &config.controller).chain_type(&config.counterpart_chain_id);
        if counterpart(&env).is_some() || !is_valid_party(&bridge, chain_type) || !is_valid_party(&token, chain_type) {
            panic_with_error!(&env, Error::InvalidConfiguration);
        }
        let counterpart = Counterpart { bridge, token, chain_type };
        env.storage().instance().set(&Key::Counterpart, &counterpart);
        Paired { counterpart }.publish(&env);
    }

    // ------------------------------------------------------------ leaving Stellar

    /// Step 1, by the sender: lock XFN to send to `recipient` on the paired chain. Nothing can be changed
    /// afterwards. If the transfer is not taken up by `refund_after`, anyone can refund it to `depositor`.
    ///
    /// `recipient` is written in the paired chain's account layout; on an EVM chain, 12 zero bytes and the address.
    /// `hashlock` is the SHA-256 of a random 32-byte secret, which the sender reveals in step 4.
    #[allow(clippy::too_many_arguments)]
    pub fn lock(
        env: Env,
        depositor: Address,
        recipient: BytesN<32>,
        amount: u128,
        minimum_recipient_amount: u128,
        hashlock: BytesN<32>,
        refund_after: u64,
        burn_before: u64,
    ) -> BytesN<32> {
        depositor.require_auth();
        let mut config = load(&env);
        let counterpart = paired(&env);
        if amount == 0 || amount > MAX_SUPPLY || minimum_recipient_amount > amount {
            panic_with_error!(&env, Error::InvalidAmount);
        }
        if !is_valid_party(&recipient, counterpart.chain_type)
            || recipient == counterpart.bridge
            || recipient == counterpart.token
        {
            panic_with_error!(&env, Error::InvalidParty);
        }
        if is_zero(&hashlock) {
            panic_with_error!(&env, Error::InvalidPreimage);
        }
        if refund_after <= env.ledger().timestamp() || burn_before <= refund_after {
            panic_with_error!(&env, Error::InvalidDeadline);
        }
        let transfer = Transfer {
            source_chain_id: config.local_chain_id,
            source_bridge: party(&env.current_contract_address()),
            source_token: party(&config.token),
            destination_chain_id: config.counterpart_chain_id,
            destination_bridge: counterpart.bridge,
            destination_token: counterpart.token,
            nonce: nonce(&env, config.nonce),
            depositor: party(&depositor),
            recipient,
            amount,
            minimum_recipient_amount,
            hashlock,
            refund_after,
            burn_before,
        };
        let id = transfer_id(&env, &transfer);
        config.nonce += 1;
        config.total_locked += amount;
        save(&env, &config);
        put_deposit(
            &env,
            &id,
            &Deposit {
                status: DepositStatus::Locked,
                transfer: transfer.clone(),
                depositor: depositor.clone(),
                registry_receipt_hash: None,
            },
        );
        // Classic assets move in full: Stellar has no transfer fee that could make the escrow smaller.
        token(&env, &config).transfer(&depositor, env.current_contract_address(), &stellar_amount(amount));
        Locked { transfer_id: id.clone(), transfer }.publish(&env);
        id
    }

    /// Step 3, by anyone: group A attests that the transfer is registered on the other chain. From here it can be
    /// refunded only after `burn_before`.
    pub fn mark_processing(env: Env, transfer_id: BytesN<32>, registry_receipt: Receipt, certificate: Certificate) {
        let config = load(&env);
        let mut deposit = deposit_in(&env, &transfer_id, DepositStatus::Locked);
        if env.ledger().timestamp() >= deposit.transfer.refund_after {
            panic_with_error!(&env, Error::InvalidDeadline);
        }
        check_receipt(&env, &registry_receipt);
        let evidence = receipt_hash(&env, &registry_receipt);
        authorize(&env, &config, Stage::RegistryFinalized, &transfer_id, &evidence, &certificate);
        deposit.status = DepositStatus::Processing;
        deposit.registry_receipt_hash = Some(evidence);
        put_deposit(&env, &transfer_id, &deposit);
        Processing { transfer_id, registry_receipt }.publish(&env);
    }

    /// Step 4, by anyone who has the sender's secret and group B's authorization: burn the locked XFN.
    pub fn burn(env: Env, transfer_id: BytesN<32>, preimage: BytesN<32>, certificate: Certificate) {
        let mut config = load(&env);
        let mut deposit = deposit_in(&env, &transfer_id, DepositStatus::Processing);
        let amount = deposit.transfer.amount;
        if env.ledger().timestamp() >= deposit.transfer.burn_before {
            panic_with_error!(&env, Error::InvalidDeadline);
        }
        if env.crypto().sha256(preimage.as_ref()).to_bytes() != deposit.transfer.hashlock {
            panic_with_error!(&env, Error::InvalidPreimage);
        }
        let evidence = deposit.registry_receipt_hash.clone().unwrap();
        authorize(&env, &config, Stage::AuthorizeBurn, &transfer_id, &evidence, &certificate);
        deposit.status = DepositStatus::Burned;
        put_deposit(&env, &transfer_id, &deposit);
        config.total_locked -= amount;
        config.total_burned += amount;
        save(&env, &config);
        let controller = ControllerClient::new(&env, &config.controller);
        token(&env, &config).transfer(&env.current_contract_address(), &config.controller, &stellar_amount(amount));
        controller.burn_for_bridge(&transfer_id, &config.counterpart_chain_id, &amount);
        Burned { transfer_id, amount, supply_after_burn: controller.supply() }.publish(&env);
    }

    /// Return a locked transfer to its sender, by anyone: after `refund_after` if it was never taken up, or after
    /// `burn_before` if it was but never burned.
    pub fn refund(env: Env, transfer_id: BytesN<32>) {
        let mut config = load(&env);
        let Some(mut deposit) = env.storage().persistent().get::<_, Deposit>(&Key::Deposit(transfer_id.clone())) else {
            panic_with_error!(&env, Error::InvalidState);
        };
        let deadline = match deposit.status {
            DepositStatus::Locked => deposit.transfer.refund_after,
            DepositStatus::Processing => deposit.transfer.burn_before,
            _ => panic_with_error!(&env, Error::InvalidState),
        };
        if env.ledger().timestamp() < deadline {
            panic_with_error!(&env, Error::InvalidDeadline);
        }
        let amount = deposit.transfer.amount;
        deposit.status = DepositStatus::Refunded;
        put_deposit(&env, &transfer_id, &deposit);
        config.total_locked -= amount;
        config.total_refunded += amount;
        save(&env, &config);
        token(&env, &config).transfer(&env.current_contract_address(), &deposit.depositor, &stellar_amount(amount));
        Refunded { transfer_id, depositor: deposit.depositor, amount }.publish(&env);
    }

    // ------------------------------------------------------------ arriving on Stellar

    /// Step 2, by anyone: open a transfer that group A attests is locked on the other chain. Mints nothing.
    pub fn register(env: Env, transfer: Transfer, lock_receipt: Receipt, certificate: Certificate) -> BytesN<32> {
        let config = load(&env);
        check_incoming(&env, &config, &transfer);
        if env.ledger().timestamp() >= transfer.refund_after {
            panic_with_error!(&env, Error::InvalidDeadline);
        }
        check_receipt(&env, &lock_receipt);
        let id = transfer_id(&env, &transfer);
        if registry(&env, &id).is_some() {
            panic_with_error!(&env, Error::InvalidState);
        }
        authorize(&env, &config, Stage::LockFinalized, &id, &receipt_hash(&env, &lock_receipt), &certificate);
        // This is the last step before the source burn, after which the sender can no longer be refunded there.
        // So what the controller would not mint now is refused here: see `mintable_by` and `can_receive`.
        let controller = ControllerClient::new(&env, &config.controller);
        let limit = controller.mintable_by(&env.current_contract_address());
        if limit == 0 {
            panic_with_error!(&env, Error::MintingClosed);
        }
        if transfer.amount > limit {
            panic_with_error!(&env, Error::InvalidAmount);
        }
        let recipient = recipient_account(&env, &transfer.recipient);
        if !controller.can_receive(&recipient) || transfer.amount > MAX_SUPPLY - controller.supply() {
            panic_with_error!(&env, Error::RecipientCannotReceive);
        }
        put(&env, &Key::Registry(id.clone()), &RegistryStatus::AwaitingBurn);
        Registered { transfer_id: id.clone(), lock_receipt }.publish(&env);
        id
    }

    /// Step 5, by anyone: mint to the recipient once both groups attest the burn on the other chain. There is no
    /// deadline: if it fails, for example because the recipient's trustline limit is too low, it can be repeated.
    pub fn mint(env: Env, transfer: Transfer, evidence: BurnEvidence, certificate: Certificate) {
        let mut config = load(&env);
        check_incoming(&env, &config, &transfer);
        check_receipt(&env, &evidence.receipt);
        let id = transfer_id(&env, &transfer);
        if registry(&env, &id) != Some(RegistryStatus::AwaitingBurn) {
            panic_with_error!(&env, Error::InvalidState);
        }
        authorize(&env, &config, Stage::BurnFinalized, &id, &evidence_hash(&env, &evidence), &certificate);
        put(&env, &Key::Registry(id.clone()), &RegistryStatus::Minted);
        config.total_minted += transfer.amount;
        save(&env, &config);
        let recipient = recipient_account(&env, &transfer.recipient);
        let (recipient_amount, fee_amount) = ControllerClient::new(&env, &config.controller).mint_for_bridge(
            &id,
            &transfer.source_chain_id,
            &evidence.receipt.transaction_reference,
            &evidence.receipt.index,
            &recipient,
            &transfer.amount,
            &transfer.minimum_recipient_amount,
        );
        Minted { transfer_id: id, recipient, gross_amount: transfer.amount, recipient_amount, fee_amount, evidence }
            .publish(&env);
    }

    /// By anyone: mint a transfer that was burned on the other chain for the bridge this one replaced, once both
    /// groups of this bridge attest that burn.
    ///
    /// The replaced bridge lost the right to mint when this one was appointed, so nothing burned for it could
    /// arrive otherwise. The transfer keeps its ID, which names the replaced bridge, and the controller mints an ID
    /// once, whichever bridge asks: neither bridge can mint it twice. It was never registered here, so there is no
    /// registration to check or to close.
    pub fn mint_inherited(env: Env, transfer: Transfer, evidence: BurnEvidence, certificate: Certificate) {
        let mut config = load(&env);
        let Some(Predecessor { bridge, counterpart }) = predecessor(&env) else {
            panic_with_error!(&env, Error::InvalidTransfer);
        };
        check_arriving(&env, &config, &transfer, &counterpart, &bridge);
        check_receipt(&env, &evidence.receipt);
        let id = transfer_id(&env, &transfer);
        authorize(&env, &config, Stage::BurnFinalized, &id, &evidence_hash(&env, &evidence), &certificate);
        config.total_inherited += transfer.amount;
        save(&env, &config);
        let recipient = recipient_account(&env, &transfer.recipient);
        let (recipient_amount, fee_amount) = ControllerClient::new(&env, &config.controller).mint_for_bridge(
            &id,
            &transfer.source_chain_id,
            &evidence.receipt.transaction_reference,
            &evidence.receipt.index,
            &recipient,
            &transfer.amount,
            &transfer.minimum_recipient_amount,
        );
        Inherited { transfer_id: id, recipient, gross_amount: transfer.amount, recipient_amount, fee_amount, evidence }
            .publish(&env);
    }

    /// Close a transfer that was refunded on the other chain, once both groups attest it. Bookkeeping only.
    pub fn cancel_registration(env: Env, transfer: Transfer, refund_receipt: Receipt, certificate: Certificate) {
        let config = load(&env);
        check_incoming(&env, &config, &transfer);
        check_receipt(&env, &refund_receipt);
        let id = transfer_id(&env, &transfer);
        if registry(&env, &id) != Some(RegistryStatus::AwaitingBurn) {
            panic_with_error!(&env, Error::InvalidState);
        }
        // The source can burn until then, so before it a refund cannot be the final word.
        if env.ledger().timestamp() < transfer.burn_before {
            panic_with_error!(&env, Error::InvalidDeadline);
        }
        authorize(&env, &config, Stage::RefundFinalized, &id, &receipt_hash(&env, &refund_receipt), &certificate);
        put(&env, &Key::Registry(id.clone()), &RegistryStatus::Cancelled);
        RegistrationCancelled { transfer_id: id, refund_receipt }.publish(&env);
    }

    // ------------------------------------------------------------ governance

    /// Announce new validators or a new administrator two days ahead. Administrator only. Replaces a waiting
    /// proposal of the same kind.
    pub fn propose(env: Env, proposal: Proposal) {
        load(&env).admin.require_auth();
        if let Proposal::Validators(validators) = &proposal {
            check_validators(&env, validators);
        }
        let slot = slot_of(&proposal);
        let ready_at = env.ledger().timestamp() + CONFIG_DELAY;
        put(&env, &Key::Pending(slot), &Pending { proposal: proposal.clone(), ready_at });
        Proposed { slot, proposal, ready_at }.publish(&env);
    }

    /// Withdraw a waiting proposal. Administrator or guardian; a handover is the administrator's alone to withdraw.
    pub fn cancel(env: Env, caller: Address, slot: Slot) {
        let config = load(&env);
        if caller != config.admin && (caller != config.guardian || slot == Slot::Admin) {
            panic_with_error!(&env, Error::NotAuthorizedRole);
        }
        caller.require_auth();
        take_pending(&env, slot);
        ProposalCancelled { slot }.publish(&env);
    }

    /// Carry out a proposal between two and nine days after it was made. Anyone may call it, except that a new
    /// administrator has to accept in person. A handover voids the old administrator's validator proposal.
    pub fn activate(env: Env, slot: Slot) {
        let Pending { proposal, ready_at } = take_pending(&env, slot);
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
                if config.guardian == config.admin {
                    config.guardian = admin.clone();
                }
                config.admin = admin;
                env.storage().persistent().remove(&Key::Pending(Slot::Validators));
            }
            Proposal::Validators(validators) => {
                config.validators = validators;
                config.epoch += 1;
            }
        }
        save(&env, &config);
        Activated { slot, proposal }.publish(&env);
    }

    /// Appoint who else may cancel proposals. Administrator only.
    pub fn set_guardian(env: Env, guardian: Address) {
        let mut config = load(&env);
        config.admin.require_auth();
        config.guardian = guardian;
        save(&env, &config);
    }

    /// Send out XFN that was transferred here without `lock`. Administrator only. Escrow is out of reach.
    pub fn recover_excess(env: Env, recipient: Address) {
        let config = load(&env);
        config.admin.require_auth();
        let token = token(&env, &config);
        let here = env.current_contract_address();
        let excess = token.balance(&here) - stellar_amount(config.total_locked);
        if excess <= 0 {
            panic_with_error!(&env, Error::InvalidAmount);
        }
        token.transfer(&here, &recipient, &excess);
    }

    // ------------------------------------------------------------ views

    pub fn config(env: Env) -> Config {
        load(&env)
    }
    pub fn counterpart(env: Env) -> Option<Counterpart> {
        counterpart(&env)
    }
    pub fn predecessor(env: Env) -> Option<Predecessor> {
        predecessor(&env)
    }
    pub fn deposit(env: Env, transfer_id: BytesN<32>) -> Option<Deposit> {
        env.storage().persistent().get(&Key::Deposit(transfer_id))
    }
    pub fn registry(env: Env, transfer_id: BytesN<32>) -> Option<RegistryStatus> {
        registry(&env, &transfer_id)
    }
    pub fn pending(env: Env, slot: Slot) -> Option<Pending> {
        env.storage().persistent().get(&Key::Pending(slot))
    }
    /// The 32 bytes that name this bridge in transfers and in the EIP-712 domain.
    pub fn party(env: Env) -> BytesN<32> {
        party(&env.current_contract_address())
    }
}

// ---------------------------------------------------------------- storage

fn load(env: &Env) -> Config {
    let ttl = env.storage().max_ttl();
    env.storage().instance().extend_ttl(ttl / 2, ttl);
    env.storage().instance().get(&Key::Config).unwrap()
}

fn counterpart(env: &Env) -> Option<Counterpart> {
    env.storage().instance().get(&Key::Counterpart)
}

fn predecessor(env: &Env) -> Option<Predecessor> {
    env.storage().instance().get(&Key::Predecessor)
}

fn save(env: &Env, config: &Config) {
    env.storage().instance().set(&Key::Config, config);
}

/// Entries of this kind are archived when their lease lapses, never deleted, so a finished transfer can never be
/// opened again.
fn put<T: IntoVal<Env, Val>>(env: &Env, key: &Key, value: &T) {
    let ttl = env.storage().max_ttl();
    env.storage().persistent().set(key, value);
    env.storage().persistent().extend_ttl(key, ttl, ttl);
}

fn put_deposit(env: &Env, id: &BytesN<32>, deposit: &Deposit) {
    put(env, &Key::Deposit(id.clone()), deposit);
}

fn deposit_in(env: &Env, id: &BytesN<32>, status: DepositStatus) -> Deposit {
    match env.storage().persistent().get::<_, Deposit>(&Key::Deposit(id.clone())) {
        Some(deposit) if deposit.status == status => deposit,
        _ => panic_with_error!(env, Error::InvalidState),
    }
}

fn registry(env: &Env, id: &BytesN<32>) -> Option<RegistryStatus> {
    env.storage().persistent().get(&Key::Registry(id.clone()))
}

fn slot_of(proposal: &Proposal) -> Slot {
    match proposal {
        Proposal::Admin(_) => Slot::Admin,
        Proposal::Validators(_) => Slot::Validators,
    }
}

fn take_pending(env: &Env, slot: Slot) -> Pending {
    let key = Key::Pending(slot);
    let Some(pending) = env.storage().persistent().get(&key) else {
        panic_with_error!(env, Error::NoSuchProposal);
    };
    env.storage().persistent().remove(&key);
    pending
}

fn token<'a>(env: &Env, config: &Config) -> token::TokenClient<'a> {
    token::TokenClient::new(env, &config.token)
}

/// Every amount is checked against `MAX_SUPPLY` before it gets here, so it fits.
fn stellar_amount(amount: u128) -> i128 {
    (amount * STELLAR_UNITS) as i128
}

// ---------------------------------------------------------------- checks

fn is_zero(value: &BytesN<32>) -> bool {
    value.to_array() == [0; 32]
}

fn paired(env: &Env) -> Counterpart {
    match counterpart(env) {
        Some(counterpart) => counterpart,
        None => panic_with_error!(env, Error::NotPaired),
    }
}

/// `InterledgerBridge._validateIncoming`.
fn check_incoming(env: &Env, config: &Config, t: &Transfer) {
    check_arriving(env, config, t, &paired(env).bridge, &party(&env.current_contract_address()));
}

/// A transfer from `source_bridge` on the paired chain to `destination_bridge` on this one.
fn check_arriving(
    env: &Env,
    config: &Config,
    t: &Transfer,
    source_bridge: &BytesN<32>,
    destination_bridge: &BytesN<32>,
) {
    let counterpart = paired(env);
    let here = party(&env.current_contract_address());
    let token = party(&config.token);
    if t.source_chain_id != config.counterpart_chain_id
        || t.source_bridge != *source_bridge
        || t.source_token != counterpart.token
        || t.destination_chain_id != config.local_chain_id
        || t.destination_bridge != *destination_bridge
        || t.destination_token != token
        || !is_valid_party(&t.recipient, RAW32)
        || t.recipient == here
        || t.recipient == token
        || !is_valid_party(&t.depositor, counterpart.chain_type)
        || t.amount == 0
        || t.amount > MAX_SUPPLY
        || t.minimum_recipient_amount > t.amount
        || is_zero(&t.hashlock)
        || t.refund_after == 0
        || t.burn_before <= t.refund_after
    {
        panic_with_error!(env, Error::InvalidTransfer);
    }
}

fn check_receipt(env: &Env, receipt: &Receipt) {
    if is_zero(&receipt.transaction_reference) || is_zero(&receipt.block_hash) || receipt.block_number == 0 {
        panic_with_error!(env, Error::InvalidReceipt);
    }
}

fn authorize(env: &Env, config: &Config, stage: Stage, id: &BytesN<32>, evidence: &BytesN<32>, c: &Certificate) {
    if c.epoch != config.epoch || env.ledger().timestamp() > c.valid_until {
        panic_with_error!(env, Error::InvalidCertificate);
    }
    // Who must sign depends only on the step, so a caller cannot ask for less.
    let (needs_a, needs_b) = match stage {
        Stage::LockFinalized | Stage::RegistryFinalized => (true, false),
        Stage::AuthorizeBurn => (false, true),
        Stage::BurnFinalized | Stage::RefundFinalized => (true, true),
    };
    let here = party(&env.current_contract_address());
    let digest = attestation_digest(env, config.local_chain_id, &here, stage, id, evidence, c.epoch, c.valid_until);
    let v = &config.validators;
    if needs_a {
        check_group(env, &digest, &c.signatures_a, &v.group_a, v.quorum_a);
    }
    if needs_b {
        check_group(env, &digest, &c.signatures_b, &v.group_b, v.quorum_b);
    }
}

fn check_group(env: &Env, digest: &BytesN<32>, signatures: &Vec<BytesN<65>>, group: &Vec<BytesN<20>>, quorum: u32) {
    if signatures.len() != quorum {
        panic_with_error!(env, Error::InvalidCertificate);
    }
    // Strictly rising addresses, so nobody is counted twice.
    let mut previous = [0; 20];
    for signature in signatures.iter() {
        match signer(env, digest, &signature) {
            Some(address) if address.to_array() > previous && group.contains(&address) => previous = address.to_array(),
            _ => panic_with_error!(env, Error::InvalidSignature),
        }
    }
}

fn check_validators(env: &Env, v: &Validators) {
    let size_ok = |group: &Vec<BytesN<20>>, quorum: u32| {
        quorum > 0 && quorum <= group.len() && group.len() <= MAX_VALIDATORS_PER_GROUP
    };
    let mut all = v.group_a.clone();
    all.append(&v.group_b);
    let distinct = all
        .iter()
        .enumerate()
        .all(|(i, member)| member.to_array() != [0; 20] && all.last_index_of(&member) == Some(i as u32));
    if !size_ok(&v.group_a, v.quorum_a) || !size_ok(&v.group_b, v.quorum_b) || !distinct {
        panic_with_error!(env, Error::InvalidConfiguration);
    }
}

#[cfg(test)]
mod test;
