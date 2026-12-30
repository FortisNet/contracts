//! Moves XFN between Solana and one other chain. The Solana side of `InterledgerBridge`, with the same transfer IDs,
//! signatures and state machine, so it pairs with the unmodified contract on an EVM chain.
//!
//! Sending from Solana: `lock`, `mark_processing`, `burn`; or `refund` if it does not complete.
//! Receiving on Solana: `register`, `mint`; or `cancel_registration` if the source refunded.
//!
//! A bridge that replaces another is created knowing it. The controller lets only the appointed bridge mint, so the
//! replaced one cannot finish what was burned for it on the other chain; the new one does, with `mint_inherited`.
//!
//! Two separate validator groups attest what happened on the other chain. Group A alone can move a transfer forward,
//! but nothing is minted without a quorum of both.
//!
//! What differs from the EVM bridge:
//! - A transaction here holds only 1,232 bytes, too few for the signatures of both groups. `certify` collects them, in
//!   one transaction or several, in a certificate account that the step itself then uses up. More signatures than the
//!   quorum are fine.
//! - Validators sign for a bridge account under an EIP-712 domain with `salt` in place of `verifyingContract`.
//! - One deployed program can hold several bridges, each an account of its own with its own validators, escrow and
//!   paired chain. The controller accepts one of them at a time.
//! - A transfer is paid out to the recipient's associated token account, which anyone can create. `register` refuses a
//!   recipient that is itself a token account or a program, a common mistake that would lose the XFN.
use anchor_lang::prelude::*;
use anchor_spl::token::{self, Mint, Token, TokenAccount, TransferChecked};
use xfn_controller::{program::XfnController, Chain, Config, Minted};
use xfn_protocol::{
    attestation_digest, evidence_hash, is_valid_party, nonce, now, receipt_hash, sha256, signer, transfer_id, Receipt,
    Route, Stage, Transfer, CONFIG_DELAY, DECIMALS, MAINNET_CHAIN_ID, MAX_SUPPLY, PROPOSAL_WINDOW, TESTNET_CHAIN_ID,
};

declare_id!("FyoQXJqQzUs8G8HUb1YvYTwHjaXGQkdzZ9gHu6eRhu5M");

/// Both groups of this size fit in one transaction, and it exceeds any set planned for the protocol.
pub const MAX_VALIDATORS_PER_GROUP: usize = 16;

#[error_code]
pub enum BridgeError {
    #[msg("Invalid configuration")]
    InvalidConfiguration,
    #[msg("The bridge is not paired")]
    NotPaired,
    #[msg("Invalid transfer")]
    InvalidTransfer,
    #[msg("Invalid amount")]
    InvalidAmount,
    #[msg("Invalid recipient")]
    InvalidRecipient,
    #[msg("Invalid hashlock")]
    InvalidHashlock,
    #[msg("Invalid deadline")]
    InvalidDeadline,
    #[msg("The transfer is not in the right state")]
    InvalidState,
    #[msg("Invalid receipt")]
    InvalidReceipt,
    #[msg("The certificate is for something else, expired or incomplete")]
    InvalidCertificate,
    #[msg("Invalid signature")]
    InvalidSignature,
    #[msg("Wrong secret")]
    InvalidPreimage,
    #[msg("The supply cap leaves no room")]
    CapExceeded,
    #[msg("Only the administrator")]
    NotAdmin,
    #[msg("Only the administrator or the guardian")]
    NotAdminOrGuardian,
    #[msg("The certificate is still valid")]
    CertificateInUse,
    #[msg("Invalid proposal")]
    InvalidProposal,
    #[msg("The proposal belongs to an earlier administrator")]
    ProposalVoid,
    #[msg("The proposal has to wait two days")]
    ProposalNotReady,
    #[msg("The proposal expired")]
    ProposalExpired,
}

/// Two groups of Ethereum addresses, because validators sign here exactly as for EVM chains.
#[derive(AnchorSerialize, AnchorDeserialize, InitSpace, Clone, Debug, PartialEq, Eq)]
pub struct Validators {
    pub quorum_a: u8,
    pub quorum_b: u8,
    #[max_len(MAX_VALIDATORS_PER_GROUP)]
    pub group_a: Vec<[u8; 20]>,
    #[max_len(MAX_VALIDATORS_PER_GROUP)]
    pub group_b: Vec<[u8; 20]>,
}

impl Validators {
    fn check(&self) -> Result<()> {
        let size_ok = |group: &Vec<[u8; 20]>, quorum: u8| {
            quorum > 0 && usize::from(quorum) <= group.len() && group.len() <= MAX_VALIDATORS_PER_GROUP
        };
        require!(
            size_ok(&self.group_a, self.quorum_a) && size_ok(&self.group_b, self.quorum_b),
            BridgeError::InvalidConfiguration
        );
        let all: Vec<&[u8; 20]> = self.group_a.iter().chain(&self.group_b).collect();
        for (i, member) in all.iter().enumerate() {
            require!(**member != [0; 20] && !all[..i].contains(member), BridgeError::InvalidConfiguration);
        }
        Ok(())
    }
}

/// Seeds: `bridge`, the controller's config, `creator`, `id`. Its address names the bridge in transfers and signatures,
/// and it is what the controller accepts as minter. Only its creator could have made it, so nobody can take the address
/// first with validators of their own.
#[account]
#[derive(InitSpace)]
pub struct Bridge {
    /// Whoever set it up. This gives no power over it.
    pub creator: Pubkey,
    /// Chosen by the creator, so that a new bridge can replace an old one.
    pub id: u64,
    pub config: Pubkey,
    pub mint: Pubkey,
    pub admin: Pubkey,
    /// May only cancel proposals.
    pub guardian: Pubkey,
    pub local_chain_id: u64,
    pub counterpart_chain_id: u64,
    /// Account layout of the other chain. Zero until the bridge is paired.
    pub counterpart_type: u8,
    pub counterpart_bridge: [u8; 32],
    pub counterpart_token: [u8; 32],
    /// The bridge on this chain that this one replaces; zero when it replaces none. Permanent. See `mint_inherited`.
    pub predecessor: [u8; 32],
    /// The bridge on the paired chain that `predecessor` was paired with.
    pub predecessor_counterpart: [u8; 32],
    pub total_locked: u64,
    pub total_burned: u64,
    pub total_minted: u64,
    /// Minted for transfers that were addressed to `predecessor`; not part of `total_minted`.
    pub total_inherited: u64,
    pub total_refunded: u64,
    /// Counts sets of validators. Certificates of an earlier set are void.
    pub epoch: u64,
    /// Counts handovers. A proposal of an earlier administrator is void.
    pub proposal_epoch: u64,
    pub bump: u8,
    pub vault_bump: u8,
    pub validators: Validators,
}

/// Seeds: `certificate`, bridge, digest. The validators who signed one step of one transfer.
#[account]
#[derive(InitSpace)]
pub struct Certificate {
    pub bridge: Pubkey,
    pub digest: [u8; 32],
    pub epoch: u64,
    pub valid_until: u64,
    /// One bit for each member of a group.
    pub signed_a: u16,
    pub signed_b: u16,
    /// Gets the rent back when the certificate is used or expired.
    pub payer: Pubkey,
    pub bump: u8,
}

#[derive(AnchorSerialize, AnchorDeserialize, Clone, Debug)]
pub struct Signature {
    pub group_b: bool,
    /// The signer's position in its group.
    pub index: u8,
    /// `r || s || v`.
    pub signature: [u8; 65],
}

#[derive(AnchorSerialize, AnchorDeserialize, InitSpace, Clone, Copy, Debug, PartialEq, Eq)]
pub enum DepositStatus {
    Locked,
    Processing,
    Burned,
    Refunded,
}

/// A transfer leaving Solana. Seeds: `deposit`, bridge, depositor, nonce.
#[account]
#[derive(InitSpace)]
pub struct Deposit {
    pub bridge: Pubkey,
    pub transfer_id: [u8; 32],
    pub status: DepositStatus,
    pub transfer: Transfer,
    pub registry_receipt_hash: [u8; 32],
}

#[derive(AnchorSerialize, AnchorDeserialize, InitSpace, Clone, Copy, Debug, PartialEq, Eq)]
pub enum RegistrationStatus {
    AwaitingBurn,
    Minted,
    Cancelled,
}

/// A transfer arriving on Solana. Seeds: `registration`, bridge, transfer ID.
#[account]
#[derive(InitSpace)]
pub struct Registration {
    pub bridge: Pubkey,
    pub transfer_id: [u8; 32],
    pub status: RegistrationStatus,
    pub recipient: Pubkey,
    pub amount: u64,
    pub minimum_recipient_amount: u64,
    pub burn_before: u64,
}

#[derive(AnchorSerialize, AnchorDeserialize, InitSpace, Clone, Debug, PartialEq, Eq)]
pub enum Proposal {
    /// Hand the administration over. The new administrator activates it in person.
    Admin(Pubkey),
    /// Replace both validator groups. Certificates of the old groups stop working.
    Validators(Validators),
}

impl Proposal {
    /// One proposal of each kind can wait at a time.
    pub fn slot(&self) -> [u8; 1] {
        [matches!(self, Proposal::Validators(_)) as u8]
    }
}

/// Seeds: `proposal`, bridge, slot.
#[account]
#[derive(InitSpace)]
pub struct Pending {
    pub proposal: Proposal,
    pub ready_at: u64,
    pub epoch: u64,
    /// Gets the rent back when the proposal is gone.
    pub payer: Pubkey,
    pub bump: u8,
}

#[event]
pub struct Paired {
    pub bridge: Pubkey,
    pub counterpart_bridge: [u8; 32],
    pub counterpart_token: [u8; 32],
    pub counterpart_type: u8,
}
#[event]
pub struct TransferLocked {
    pub bridge: Pubkey,
    pub transfer_id: [u8; 32],
    pub transfer: Transfer,
}
#[event]
pub struct TransferRegistered {
    pub bridge: Pubkey,
    pub transfer_id: [u8; 32],
    pub lock_receipt: Receipt,
}
#[event]
pub struct TransferProcessing {
    pub bridge: Pubkey,
    pub transfer_id: [u8; 32],
    pub registry_receipt: Receipt,
}
#[event]
pub struct TransferBurned {
    pub bridge: Pubkey,
    pub transfer_id: [u8; 32],
    pub amount: u64,
    pub supply_after_burn: u64,
}
#[event]
pub struct TransferMinted {
    pub bridge: Pubkey,
    pub transfer_id: [u8; 32],
    pub recipient: Pubkey,
    pub gross_amount: u64,
    pub recipient_amount: u64,
    pub fee_amount: u64,
    pub burn_receipt: Receipt,
}
#[event]
pub struct TransferInherited {
    pub bridge: Pubkey,
    pub transfer_id: [u8; 32],
    pub recipient: Pubkey,
    pub gross_amount: u64,
    pub recipient_amount: u64,
    pub fee_amount: u64,
    pub burn_receipt: Receipt,
}
#[event]
pub struct TransferRefunded {
    pub bridge: Pubkey,
    pub transfer_id: [u8; 32],
    pub depositor: Pubkey,
    pub amount: u64,
}
#[event]
pub struct RegistrationCancelled {
    pub bridge: Pubkey,
    pub transfer_id: [u8; 32],
    pub refund_receipt: Receipt,
}
#[event]
pub struct Proposed {
    pub bridge: Pubkey,
    pub proposal: Proposal,
    pub ready_at: u64,
}
#[event]
pub struct ProposalCancelled {
    pub bridge: Pubkey,
    pub proposal: Proposal,
}
#[event]
pub struct Activated {
    pub bridge: Pubkey,
    pub proposal: Proposal,
}

#[program]
pub mod xfn_bridge {
    use super::*;

    // -------------------------------------------------------- setup

    /// Create a bridge, by anyone. The token's administrator becomes the bridge's, and the bridge has no power until that
    /// administrator appoints it on the controller. Both chain IDs are permanent. A program cannot tell which Solana
    /// network it is on, so `local_chain_id` has to be right.
    ///
    /// A bridge that replaces another names it in `predecessor`, and in `predecessor_counterpart` the bridge on the
    /// paired chain that one was paired with. Both are zero otherwise, and permanent.
    pub fn initialize(
        ctx: Context<Initialize>,
        id: u64,
        local_chain_id: u64,
        counterpart_chain_id: u64,
        validators: Validators,
        predecessor: [u8; 32],
        predecessor_counterpart: [u8; 32],
    ) -> Result<()> {
        require!([MAINNET_CHAIN_ID, TESTNET_CHAIN_ID].contains(&local_chain_id), BridgeError::InvalidConfiguration);
        require!(
            counterpart_chain_id != 0 && counterpart_chain_id != local_chain_id,
            BridgeError::InvalidConfiguration
        );
        validators.check()?;
        let (bumps, a) = (ctx.bumps, ctx.accounts);
        // Both or neither. A bridge cannot replace itself or the token.
        require!(
            (predecessor == [0; 32]) == (predecessor_counterpart == [0; 32])
                && predecessor != a.bridge.key().to_bytes()
                && predecessor != a.mint.key().to_bytes(),
            BridgeError::InvalidConfiguration
        );
        a.bridge.set_inner(Bridge {
            creator: a.creator.key(),
            id,
            config: a.config.key(),
            mint: a.mint.key(),
            admin: a.config.admin,
            guardian: a.config.admin,
            local_chain_id,
            counterpart_chain_id,
            counterpart_type: 0,
            counterpart_bridge: [0; 32],
            counterpart_token: [0; 32],
            predecessor,
            predecessor_counterpart,
            total_locked: 0,
            total_burned: 0,
            total_minted: 0,
            total_inherited: 0,
            total_refunded: 0,
            epoch: 1,
            proposal_epoch: 0,
            bump: bumps.bridge,
            vault_bump: bumps.vault,
            validators,
        });
        Ok(())
    }

    /// Pair with the bridge and token on the other chain. Once, for good. Administrator only. The controller must have
    /// registered that chain. Remote addresses cannot be checked from here, so check them before calling.
    pub fn set_counterpart(ctx: Context<SetCounterpart>, bridge: [u8; 32], token: [u8; 32]) -> Result<()> {
        let kind = ctx.accounts.chain.kind;
        let b = &mut ctx.accounts.bridge;
        require!(
            b.counterpart_type == 0 && is_valid_party(&bridge, kind) && is_valid_party(&token, kind),
            BridgeError::InvalidConfiguration
        );
        b.counterpart_type = kind;
        b.counterpart_bridge = bridge;
        b.counterpart_token = token;
        emit!(Paired { bridge: b.key(), counterpart_bridge: bridge, counterpart_token: token, counterpart_type: kind });
        Ok(())
    }

    // -------------------------------------------------------- certificates

    /// Record validators' signatures over one step of one transfer, by anyone. Can be repeated until the quorum is
    /// complete. It has no effect other than letting that step go ahead.
    #[allow(clippy::too_many_arguments)]
    pub fn certify(
        ctx: Context<Certify>,
        digest: [u8; 32],
        stage: Stage,
        transfer_id: [u8; 32],
        evidence: [u8; 32],
        epoch: u64,
        valid_until: u64,
        signatures: Vec<Signature>,
    ) -> Result<()> {
        let bridge = &ctx.accounts.bridge;
        require!(epoch == bridge.epoch && now()? <= valid_until, BridgeError::InvalidCertificate);
        require!(!signatures.is_empty(), BridgeError::InvalidSignature);
        let expected = attestation_digest(
            bridge.local_chain_id,
            &bridge.key().to_bytes(),
            stage,
            &transfer_id,
            &evidence,
            epoch,
            valid_until,
        );
        require!(digest == expected, BridgeError::InvalidCertificate);
        let certificate = &mut ctx.accounts.certificate;
        if certificate.payer == Pubkey::default() {
            certificate.set_inner(Certificate {
                bridge: bridge.key(),
                digest,
                epoch,
                valid_until,
                signed_a: 0,
                signed_b: 0,
                payer: ctx.accounts.payer.key(),
                bump: ctx.bumps.certificate,
            });
        }
        for s in &signatures {
            let group = if s.group_b { &bridge.validators.group_b } else { &bridge.validators.group_a };
            let member = group.get(usize::from(s.index)).ok_or(BridgeError::InvalidSignature)?;
            require!(signer(&digest, &s.signature) == Some(*member), BridgeError::InvalidSignature);
            // Setting a bit twice counts nobody twice.
            let signed = if s.group_b { &mut certificate.signed_b } else { &mut certificate.signed_a };
            *signed |= 1 << s.index;
        }
        Ok(())
    }

    /// Give the rent of a certificate that can no longer be used back to whoever paid it. By anyone.
    pub fn close_certificate(ctx: Context<CloseCertificate>) -> Result<()> {
        let c = &ctx.accounts.certificate;
        require!(c.epoch != ctx.accounts.bridge.epoch || now()? > c.valid_until, BridgeError::CertificateInUse);
        Ok(())
    }

    // -------------------------------------------------------- leaving Solana

    /// Step 1, by the sender: lock XFN to send to `recipient` on the paired chain. Nothing can be changed afterwards.
    /// If the transfer is not taken up by `refund_after`, anyone can refund it.
    ///
    /// `sequence` is any number the sender has not used here before. `recipient` is written in the paired chain's
    /// account layout; on an EVM chain, 12 zero bytes and the address. `hashlock` is the SHA-256 of a random 32-byte
    /// secret, which the sender reveals in step 4.
    #[allow(clippy::too_many_arguments)]
    pub fn lock(
        ctx: Context<Lock>,
        sequence: u64,
        recipient: [u8; 32],
        amount: u64,
        minimum_recipient_amount: u64,
        hashlock: [u8; 32],
        refund_after: u64,
        burn_before: u64,
    ) -> Result<()> {
        let bridge = &mut ctx.accounts.bridge;
        require!(bridge.counterpart_type != 0, BridgeError::NotPaired);
        require!(amount > 0 && minimum_recipient_amount <= amount, BridgeError::InvalidAmount);
        require!(
            is_valid_party(&recipient, bridge.counterpart_type)
                && recipient != bridge.counterpart_bridge
                && recipient != bridge.counterpart_token,
            BridgeError::InvalidRecipient
        );
        require!(hashlock != [0; 32], BridgeError::InvalidHashlock);
        require!(now()? < refund_after && refund_after < burn_before, BridgeError::InvalidDeadline);
        let transfer = Transfer {
            nonce: nonce(sequence),
            depositor: ctx.accounts.depositor.key().to_bytes(),
            recipient,
            amount,
            minimum_recipient_amount,
            hashlock,
            refund_after,
            burn_before,
        };
        let id = transfer_id(&outgoing(bridge), &transfer);
        bridge.total_locked += amount;
        emit!(TransferLocked { bridge: bridge.key(), transfer_id: id, transfer: transfer.clone() });
        ctx.accounts.deposit.set_inner(Deposit {
            bridge: bridge.key(),
            transfer_id: id,
            status: DepositStatus::Locked,
            transfer,
            registry_receipt_hash: [0; 32],
        });
        let a = &ctx.accounts;
        token::transfer_checked(
            CpiContext::new(
                token::ID,
                TransferChecked {
                    from: a.depositor_token.to_account_info(),
                    mint: a.mint.to_account_info(),
                    to: a.vault.to_account_info(),
                    authority: a.depositor.to_account_info(),
                },
            ),
            amount,
            DECIMALS,
        )
    }

    /// Step 3, by anyone: group A attests that the transfer is registered on the other chain. From here it can be
    /// refunded only after `burn_before`.
    pub fn mark_processing(ctx: Context<MarkProcessing>, registry_receipt: Receipt) -> Result<()> {
        let deposit = &mut ctx.accounts.deposit;
        require!(deposit.status == DepositStatus::Locked, BridgeError::InvalidState);
        require!(now()? < deposit.transfer.refund_after, BridgeError::InvalidDeadline);
        require!(registry_receipt.is_complete(), BridgeError::InvalidReceipt);
        let evidence = receipt_hash(&registry_receipt);
        let (bridge, certificate) = (&ctx.accounts.bridge, &ctx.accounts.certificate);
        authorize(bridge, certificate, Stage::RegistryFinalized, &deposit.transfer_id, &evidence)?;
        deposit.status = DepositStatus::Processing;
        deposit.registry_receipt_hash = evidence;
        emit!(TransferProcessing { bridge: bridge.key(), transfer_id: deposit.transfer_id, registry_receipt });
        Ok(())
    }

    /// Step 4, by anyone who has the sender's secret and group B's authorization: burn the locked XFN.
    pub fn burn(ctx: Context<BurnTransfer>, preimage: [u8; 32]) -> Result<()> {
        let deposit = &mut ctx.accounts.deposit;
        require!(deposit.status == DepositStatus::Processing, BridgeError::InvalidState);
        require!(now()? < deposit.transfer.burn_before, BridgeError::InvalidDeadline);
        require!(sha256(&[&preimage]) == deposit.transfer.hashlock, BridgeError::InvalidPreimage);
        let (id, amount) = (deposit.transfer_id, deposit.transfer.amount);
        let bridge = &mut ctx.accounts.bridge;
        authorize(bridge, &ctx.accounts.certificate, Stage::AuthorizeBurn, &id, &deposit.registry_receipt_hash)?;
        deposit.status = DepositStatus::Burned;
        bridge.total_locked -= amount;
        bridge.total_burned += amount;
        let a = &ctx.accounts;
        let accounts = xfn_controller::cpi::accounts::BurnForBridge {
            bridge: a.bridge.to_account_info(),
            config: a.config.to_account_info(),
            mint: a.mint.to_account_info(),
            chain: a.chain.to_account_info(),
            source: a.vault.to_account_info(),
            token_program: a.token_program.to_account_info(),
        };
        let supply_after_burn = xfn_controller::cpi::burn_for_bridge(
            CpiContext::new_with_signer(xfn_controller::ID, accounts, &[&seeds(&a.bridge, &a.bridge.id.to_le_bytes())]),
            id,
            a.bridge.counterpart_chain_id,
            amount,
        )?
        .get();
        emit!(TransferBurned { bridge: a.bridge.key(), transfer_id: id, amount, supply_after_burn });
        Ok(())
    }

    /// Return a locked transfer to its sender, by anyone: after `refund_after` if it was never taken up, or after
    /// `burn_before` if it was but never burned.
    pub fn refund(ctx: Context<Refund>) -> Result<()> {
        let deposit = &mut ctx.accounts.deposit;
        let deadline = match deposit.status {
            DepositStatus::Locked => deposit.transfer.refund_after,
            DepositStatus::Processing => deposit.transfer.burn_before,
            _ => return err!(BridgeError::InvalidState),
        };
        require!(now()? >= deadline, BridgeError::InvalidDeadline);
        let (id, amount) = (deposit.transfer_id, deposit.transfer.amount);
        deposit.status = DepositStatus::Refunded;
        let bridge = &mut ctx.accounts.bridge;
        bridge.total_locked -= amount;
        bridge.total_refunded += amount;
        let a = &ctx.accounts;
        release(&a.bridge, &a.mint, &a.vault, &a.depositor_token, amount)?;
        emit!(TransferRefunded { bridge: a.bridge.key(), transfer_id: id, depositor: a.depositor.key(), amount });
        Ok(())
    }

    // -------------------------------------------------------- arriving on Solana

    /// Step 2, by anyone: open a transfer that group A attests is locked on the other chain. Mints nothing.
    ///
    /// The chains, bridges and tokens of the transfer are not asked for but filled in here. A transfer between any
    /// others has another ID, which the certificate does not cover.
    pub fn register(ctx: Context<Register>, id: [u8; 32], transfer: Transfer, lock_receipt: Receipt) -> Result<()> {
        let bridge = &ctx.accounts.bridge;
        require!(bridge.counterpart_type != 0, BridgeError::NotPaired);
        require!(
            is_valid_party(&transfer.depositor, bridge.counterpart_type)
                && transfer.amount > 0
                && transfer.amount <= MAX_SUPPLY
                && transfer.minimum_recipient_amount <= transfer.amount
                && transfer.hashlock != [0; 32]
                && transfer.refund_after > 0
                && transfer.burn_before > transfer.refund_after,
            BridgeError::InvalidTransfer
        );
        require!(now()? < transfer.refund_after, BridgeError::InvalidDeadline);
        require!(lock_receipt.is_complete(), BridgeError::InvalidReceipt);
        require!(id == transfer_id(&incoming(bridge), &transfer), BridgeError::InvalidTransfer);
        authorize(bridge, &ctx.accounts.certificate, Stage::LockFinalized, &id, &receipt_hash(&lock_receipt))?;

        // This is the last step before the source burns, so refusing here gets the sender a refund.
        let recipient = &ctx.accounts.recipient;
        require!(
            recipient.key() != Pubkey::default()
                && recipient.key() != bridge.key()
                && !recipient.executable
                && *recipient.owner != token::ID
                && *recipient.owner != TOKEN_2022,
            BridgeError::InvalidRecipient
        );
        let supply = ctx.accounts.mint.supply;
        require!(supply <= MAX_SUPPLY && transfer.amount <= MAX_SUPPLY - supply, BridgeError::CapExceeded);
        let bridge = bridge.key();
        ctx.accounts.registration.set_inner(Registration {
            bridge,
            transfer_id: id,
            status: RegistrationStatus::AwaitingBurn,
            recipient: ctx.accounts.recipient.key(),
            amount: transfer.amount,
            minimum_recipient_amount: transfer.minimum_recipient_amount,
            burn_before: transfer.burn_before,
        });
        emit!(TransferRegistered { bridge, transfer_id: id, lock_receipt });
        Ok(())
    }

    /// Step 5, by anyone: mint to the recipient once both groups attest the burn on the other chain. There is no
    /// deadline: if it fails, it can be repeated.
    pub fn mint(ctx: Context<MintTransfer>, burn_receipt: Receipt, supply_after_burn: u64) -> Result<()> {
        let registration = &mut ctx.accounts.registration;
        require!(registration.status == RegistrationStatus::AwaitingBurn, BridgeError::InvalidState);
        require!(burn_receipt.is_complete(), BridgeError::InvalidReceipt);
        let (id, amount) = (registration.transfer_id, registration.amount);
        let evidence = evidence_hash(&burn_receipt, supply_after_burn);
        let bridge = &mut ctx.accounts.bridge;
        authorize(bridge, &ctx.accounts.certificate, Stage::BurnFinalized, &id, &evidence)?;
        registration.status = RegistrationStatus::Minted;
        bridge.total_minted += amount;
        let a = &ctx.accounts;
        let accounts = xfn_controller::cpi::accounts::MintForBridge {
            payer: a.payer.to_account_info(),
            bridge: a.bridge.to_account_info(),
            config: a.config.to_account_info(),
            mint: a.mint.to_account_info(),
            chain: a.chain.to_account_info(),
            mint_record: a.mint_record.to_account_info(),
            burn_record: a.burn_record.to_account_info(),
            recipient: a.recipient.to_account_info(),
            recipient_token: a.recipient_token.to_account_info(),
            treasury_token: a.treasury_token.as_ref().map(|account| account.to_account_info()),
            token_program: a.token_program.to_account_info(),
            system_program: a.system_program.to_account_info(),
        };
        let Minted { recipient_amount, fee_amount } = xfn_controller::cpi::mint_for_bridge(
            CpiContext::new_with_signer(xfn_controller::ID, accounts, &[&seeds(&a.bridge, &a.bridge.id.to_le_bytes())]),
            id,
            a.bridge.counterpart_chain_id,
            burn_receipt.transaction_reference,
            burn_receipt.index,
            amount,
            a.registration.minimum_recipient_amount,
        )?
        .get();
        emit!(TransferMinted {
            bridge: a.bridge.key(),
            transfer_id: id,
            recipient: a.recipient.key(),
            gross_amount: amount,
            recipient_amount,
            fee_amount,
            burn_receipt,
        });
        Ok(())
    }

    /// Mint a transfer that was burned on the other chain for the bridge this one replaced, once both groups of this
    /// bridge attest that burn. By anyone.
    ///
    /// The replaced bridge can no longer mint, so nothing burned for it could arrive otherwise. The transfer keeps its
    /// ID, which names the replaced bridge, and the controller mints an ID once, whichever bridge asks: neither bridge
    /// can mint it twice. It was registered at the replaced bridge, which checked its recipient, and never here, so
    /// there is no registration to read or to close. As in `register`, the route is not asked for but filled in.
    pub fn mint_inherited(
        ctx: Context<MintInherited>,
        transfer: Transfer,
        burn_receipt: Receipt,
        supply_after_burn: u64,
    ) -> Result<()> {
        let bridge = &mut ctx.accounts.bridge;
        require!(bridge.counterpart_type != 0, BridgeError::NotPaired);
        require!(
            bridge.predecessor != [0; 32]
                && is_valid_party(&transfer.depositor, bridge.counterpart_type)
                && transfer.amount > 0
                && transfer.amount <= MAX_SUPPLY
                && transfer.minimum_recipient_amount <= transfer.amount
                && transfer.hashlock != [0; 32]
                && transfer.refund_after > 0
                && transfer.burn_before > transfer.refund_after,
            BridgeError::InvalidTransfer
        );
        let recipient = ctx.accounts.recipient.key();
        require!(
            recipient != Pubkey::default() && recipient != bridge.key() && recipient != bridge.mint,
            BridgeError::InvalidRecipient
        );
        require!(burn_receipt.is_complete(), BridgeError::InvalidReceipt);
        let id = transfer_id(&inherited(bridge), &transfer);
        let evidence = evidence_hash(&burn_receipt, supply_after_burn);
        authorize(bridge, &ctx.accounts.certificate, Stage::BurnFinalized, &id, &evidence)?;
        bridge.total_inherited += transfer.amount;
        let a = &ctx.accounts;
        let accounts = xfn_controller::cpi::accounts::MintForBridge {
            payer: a.payer.to_account_info(),
            bridge: a.bridge.to_account_info(),
            config: a.config.to_account_info(),
            mint: a.mint.to_account_info(),
            chain: a.chain.to_account_info(),
            mint_record: a.mint_record.to_account_info(),
            burn_record: a.burn_record.to_account_info(),
            recipient: a.recipient.to_account_info(),
            recipient_token: a.recipient_token.to_account_info(),
            treasury_token: a.treasury_token.as_ref().map(|account| account.to_account_info()),
            token_program: a.token_program.to_account_info(),
            system_program: a.system_program.to_account_info(),
        };
        let Minted { recipient_amount, fee_amount } = xfn_controller::cpi::mint_for_bridge(
            CpiContext::new_with_signer(xfn_controller::ID, accounts, &[&seeds(&a.bridge, &a.bridge.id.to_le_bytes())]),
            id,
            a.bridge.counterpart_chain_id,
            burn_receipt.transaction_reference,
            burn_receipt.index,
            transfer.amount,
            transfer.minimum_recipient_amount,
        )?
        .get();
        emit!(TransferInherited {
            bridge: a.bridge.key(),
            transfer_id: id,
            recipient,
            gross_amount: transfer.amount,
            recipient_amount,
            fee_amount,
            burn_receipt,
        });
        Ok(())
    }

    /// Close a transfer that was refunded on the other chain, once both groups attest it. Bookkeeping only.
    pub fn cancel_registration(ctx: Context<CancelRegistration>, refund_receipt: Receipt) -> Result<()> {
        let registration = &mut ctx.accounts.registration;
        require!(registration.status == RegistrationStatus::AwaitingBurn, BridgeError::InvalidState);
        require!(refund_receipt.is_complete(), BridgeError::InvalidReceipt);
        // The source can burn until then, so before it a refund cannot be the final word.
        require!(now()? >= registration.burn_before, BridgeError::InvalidDeadline);
        let (bridge, id) = (&ctx.accounts.bridge, registration.transfer_id);
        let evidence = receipt_hash(&refund_receipt);
        authorize(bridge, &ctx.accounts.certificate, Stage::RefundFinalized, &id, &evidence)?;
        registration.status = RegistrationStatus::Cancelled;
        emit!(RegistrationCancelled { bridge: bridge.key(), transfer_id: id, refund_receipt });
        Ok(())
    }

    // -------------------------------------------------------- governance

    /// Announce new validators or a new administrator two days ahead. Administrator only. Replaces a waiting proposal
    /// of the same kind.
    pub fn propose(ctx: Context<Propose>, proposal: Proposal) -> Result<()> {
        let bridge = &ctx.accounts.bridge;
        match &proposal {
            Proposal::Admin(admin) => {
                require!(*admin != bridge.admin && *admin != Pubkey::default(), BridgeError::InvalidProposal)
            }
            Proposal::Validators(validators) => validators.check()?,
        }
        let ready_at = now()? + CONFIG_DELAY;
        let epoch = bridge.proposal_epoch;
        let pending = &mut ctx.accounts.pending;
        // Whoever paid for the account of an earlier proposal keeps the claim to its rent.
        let payer = if pending.payer == Pubkey::default() { ctx.accounts.admin.key() } else { pending.payer };
        pending.set_inner(Pending { proposal: proposal.clone(), ready_at, epoch, payer, bump: ctx.bumps.pending });
        emit!(Proposed { bridge: ctx.accounts.bridge.key(), proposal, ready_at });
        Ok(())
    }

    /// Withdraw a proposal. Administrator or guardian.
    pub fn cancel(ctx: Context<Cancel>) -> Result<()> {
        let (bridge, proposal) = (ctx.accounts.bridge.key(), ctx.accounts.pending.proposal.clone());
        emit!(ProposalCancelled { bridge, proposal });
        Ok(())
    }

    /// Carry out a proposal between two and nine days after it was made. Anyone may call it, except that a new
    /// administrator has to accept in person. A handover voids the old administrator's proposals.
    pub fn activate(ctx: Context<Activate>) -> Result<()> {
        let bridge = &mut ctx.accounts.bridge;
        let pending = &ctx.accounts.pending;
        let now = now()?;
        require!(pending.epoch == bridge.proposal_epoch, BridgeError::ProposalVoid);
        require!(now >= pending.ready_at, BridgeError::ProposalNotReady);
        require!(now <= pending.ready_at + PROPOSAL_WINDOW, BridgeError::ProposalExpired);
        match &pending.proposal {
            Proposal::Admin(admin) => {
                let signer = ctx.accounts.new_admin.as_ref().ok_or(BridgeError::NotAdmin)?;
                require_keys_eq!(signer.key(), *admin, BridgeError::NotAdmin);
                if bridge.guardian == bridge.admin {
                    bridge.guardian = *admin;
                }
                bridge.admin = *admin;
                bridge.proposal_epoch += 1;
            }
            Proposal::Validators(validators) => {
                bridge.validators = validators.clone();
                bridge.epoch += 1;
            }
        }
        emit!(Activated { bridge: bridge.key(), proposal: pending.proposal.clone() });
        Ok(())
    }

    /// Appoint who else may cancel proposals. Administrator only.
    pub fn set_guardian(ctx: Context<Administer>, guardian: Pubkey) -> Result<()> {
        ctx.accounts.bridge.guardian = guardian;
        Ok(())
    }

    /// Send out XFN that was transferred to the vault without `lock`. Administrator only. Escrow is out of reach.
    pub fn recover_excess(ctx: Context<RecoverExcess>) -> Result<()> {
        let a = &ctx.accounts;
        let excess = a.vault.amount - a.bridge.total_locked;
        require!(excess > 0, BridgeError::InvalidAmount);
        release(&a.bridge, &a.mint, &a.vault, &a.recipient_token, excess)
    }
}

const TOKEN_2022: Pubkey = pubkey!("TokenzQdBNbLqP5VEhdkAS6EPFLC1PHnBqCXEpPxuEb");

fn outgoing(b: &Account<Bridge>) -> Route {
    Route {
        source_chain_id: b.local_chain_id,
        source_bridge: b.key().to_bytes(),
        source_token: b.mint.to_bytes(),
        destination_chain_id: b.counterpart_chain_id,
        destination_bridge: b.counterpart_bridge,
        destination_token: b.counterpart_token,
    }
}

fn incoming(b: &Account<Bridge>) -> Route {
    Route {
        source_chain_id: b.counterpart_chain_id,
        source_bridge: b.counterpart_bridge,
        source_token: b.counterpart_token,
        destination_chain_id: b.local_chain_id,
        destination_bridge: b.key().to_bytes(),
        destination_token: b.mint.to_bytes(),
    }
}

/// The route of a transfer that was on its way to the bridge this one replaced.
fn inherited(b: &Account<Bridge>) -> Route {
    Route { source_bridge: b.predecessor_counterpart, destination_bridge: b.predecessor, ..incoming(b) }
}

fn seeds<'a>(bridge: &'a Bridge, id: &'a [u8; 8]) -> [&'a [u8]; 5] {
    [b"bridge", bridge.config.as_ref(), bridge.creator.as_ref(), id, std::slice::from_ref(&bridge.bump)]
}

/// The certificate is for exactly this step of this transfer, by the current validators, and complete.
fn authorize(
    bridge: &Account<Bridge>,
    c: &Certificate,
    stage: Stage,
    id: &[u8; 32],
    evidence: &[u8; 32],
) -> Result<()> {
    let bridge_party = bridge.key().to_bytes();
    let digest = attestation_digest(bridge.local_chain_id, &bridge_party, stage, id, evidence, c.epoch, c.valid_until);
    let (needs_a, needs_b) = stage.signers();
    let enough = |signed: u16, quorum: u8| signed.count_ones() >= u32::from(quorum);
    require!(
        c.digest == digest
            && c.epoch == bridge.epoch
            && now()? <= c.valid_until
            && (!needs_a || enough(c.signed_a, bridge.validators.quorum_a))
            && (!needs_b || enough(c.signed_b, bridge.validators.quorum_b)),
        BridgeError::InvalidCertificate
    );
    Ok(())
}

/// Send XFN out of the vault.
fn release<'info>(
    bridge: &Account<'info, Bridge>,
    mint: &Account<'info, Mint>,
    vault: &Account<'info, TokenAccount>,
    to: &Account<'info, TokenAccount>,
    amount: u64,
) -> Result<()> {
    let accounts = TransferChecked {
        from: vault.to_account_info(),
        mint: mint.to_account_info(),
        to: to.to_account_info(),
        authority: bridge.to_account_info(),
    };
    let id = bridge.id.to_le_bytes();
    token::transfer_checked(CpiContext::new_with_signer(token::ID, accounts, &[&seeds(bridge, &id)]), amount, DECIMALS)
}

// ---------------------------------------------------------------- accounts

#[derive(Accounts)]
#[instruction(id: u64)]
pub struct Initialize<'info> {
    #[account(mut)]
    pub creator: Signer<'info>,
    /// Owned by the controller program, so it is the configuration of a token that program controls.
    #[account(has_one = mint)]
    pub config: Box<Account<'info, Config>>,
    pub mint: Box<Account<'info, Mint>>,
    #[account(
        init, payer = creator, space = 8 + Bridge::INIT_SPACE,
        seeds = [b"bridge", config.key().as_ref(), creator.key().as_ref(), &id.to_le_bytes()], bump,
    )]
    pub bridge: Box<Account<'info, Bridge>>,
    /// Escrow of the transfers leaving Solana.
    #[account(
        init, payer = creator, token::mint = mint, token::authority = bridge,
        seeds = [b"vault", bridge.key().as_ref()], bump,
    )]
    pub vault: Box<Account<'info, TokenAccount>>,
    pub token_program: Program<'info, Token>,
    pub system_program: Program<'info, System>,
}

#[derive(Accounts)]
pub struct SetCounterpart<'info> {
    #[account(address = bridge.admin @ BridgeError::NotAdmin)]
    pub admin: Signer<'info>,
    #[account(mut)]
    pub bridge: Box<Account<'info, Bridge>>,
    /// Exists only if the controller has registered the chain.
    #[account(
        seeds = [b"chain", bridge.config.as_ref(), &bridge.counterpart_chain_id.to_le_bytes()], bump = chain.bump,
        seeds::program = xfn_controller::ID,
    )]
    pub chain: Box<Account<'info, Chain>>,
}

#[derive(Accounts)]
#[instruction(digest: [u8; 32])]
pub struct Certify<'info> {
    #[account(mut)]
    pub payer: Signer<'info>,
    pub bridge: Box<Account<'info, Bridge>>,
    #[account(
        init_if_needed, payer = payer, space = 8 + Certificate::INIT_SPACE,
        seeds = [b"certificate", bridge.key().as_ref(), digest.as_ref()], bump,
    )]
    pub certificate: Box<Account<'info, Certificate>>,
    pub system_program: Program<'info, System>,
}

#[derive(Accounts)]
pub struct CloseCertificate<'info> {
    pub bridge: Box<Account<'info, Bridge>>,
    #[account(mut, has_one = bridge, close = certificate_payer)]
    pub certificate: Box<Account<'info, Certificate>>,
    /// CHECK: whoever paid for the certificate.
    #[account(mut, address = certificate.payer)]
    pub certificate_payer: UncheckedAccount<'info>,
}

#[derive(Accounts)]
#[instruction(sequence: u64)]
pub struct Lock<'info> {
    #[account(mut)]
    pub payer: Signer<'info>,
    pub depositor: Signer<'info>,
    #[account(mut, token::mint = mint, token::authority = depositor)]
    pub depositor_token: Box<Account<'info, TokenAccount>>,
    #[account(mut, has_one = mint)]
    pub bridge: Box<Account<'info, Bridge>>,
    pub mint: Box<Account<'info, Mint>>,
    #[account(mut, seeds = [b"vault", bridge.key().as_ref()], bump = bridge.vault_bump)]
    pub vault: Box<Account<'info, TokenAccount>>,
    #[account(
        init, payer = payer, space = 8 + Deposit::INIT_SPACE,
        seeds = [b"deposit", bridge.key().as_ref(), depositor.key().as_ref(), &sequence.to_le_bytes()], bump,
    )]
    pub deposit: Box<Account<'info, Deposit>>,
    pub token_program: Program<'info, Token>,
    pub system_program: Program<'info, System>,
}

#[derive(Accounts)]
pub struct MarkProcessing<'info> {
    pub bridge: Box<Account<'info, Bridge>>,
    #[account(mut, has_one = bridge)]
    pub deposit: Box<Account<'info, Deposit>>,
    #[account(mut, has_one = bridge, close = certificate_payer)]
    pub certificate: Box<Account<'info, Certificate>>,
    /// CHECK: whoever paid for the certificate.
    #[account(mut, address = certificate.payer)]
    pub certificate_payer: UncheckedAccount<'info>,
}

#[derive(Accounts)]
pub struct BurnTransfer<'info> {
    #[account(mut, has_one = mint, has_one = config)]
    pub bridge: Box<Account<'info, Bridge>>,
    #[account(mut, has_one = bridge)]
    pub deposit: Box<Account<'info, Deposit>>,
    #[account(mut, has_one = bridge, close = certificate_payer)]
    pub certificate: Box<Account<'info, Certificate>>,
    /// CHECK: whoever paid for the certificate.
    #[account(mut, address = certificate.payer)]
    pub certificate_payer: UncheckedAccount<'info>,
    pub config: Box<Account<'info, Config>>,
    #[account(mut)]
    pub mint: Box<Account<'info, Mint>>,
    /// CHECK: checked by the controller.
    pub chain: UncheckedAccount<'info>,
    #[account(mut, seeds = [b"vault", bridge.key().as_ref()], bump = bridge.vault_bump)]
    pub vault: Box<Account<'info, TokenAccount>>,
    pub controller_program: Program<'info, XfnController>,
    pub token_program: Program<'info, Token>,
}

#[derive(Accounts)]
pub struct Refund<'info> {
    #[account(mut, has_one = mint)]
    pub bridge: Box<Account<'info, Bridge>>,
    #[account(mut, has_one = bridge)]
    pub deposit: Box<Account<'info, Deposit>>,
    pub mint: Box<Account<'info, Mint>>,
    #[account(mut, seeds = [b"vault", bridge.key().as_ref()], bump = bridge.vault_bump)]
    pub vault: Box<Account<'info, TokenAccount>>,
    /// CHECK: the sender of the transfer.
    #[account(address = Pubkey::new_from_array(deposit.transfer.depositor))]
    pub depositor: UncheckedAccount<'info>,
    #[account(mut, associated_token::mint = mint, associated_token::authority = depositor)]
    pub depositor_token: Box<Account<'info, TokenAccount>>,
    pub token_program: Program<'info, Token>,
}

#[derive(Accounts)]
#[instruction(id: [u8; 32], transfer: Transfer)]
pub struct Register<'info> {
    #[account(mut)]
    pub payer: Signer<'info>,
    #[account(has_one = mint)]
    pub bridge: Box<Account<'info, Bridge>>,
    pub mint: Box<Account<'info, Mint>>,
    #[account(
        init, payer = payer, space = 8 + Registration::INIT_SPACE,
        seeds = [b"registration", bridge.key().as_ref(), id.as_ref()], bump,
    )]
    pub registration: Box<Account<'info, Registration>>,
    #[account(mut, has_one = bridge, close = certificate_payer)]
    pub certificate: Box<Account<'info, Certificate>>,
    /// CHECK: whoever paid for the certificate.
    #[account(mut, address = certificate.payer)]
    pub certificate_payer: UncheckedAccount<'info>,
    /// CHECK: the wallet; `register` refuses what cannot be one.
    #[account(address = Pubkey::new_from_array(transfer.recipient) @ BridgeError::InvalidRecipient)]
    pub recipient: UncheckedAccount<'info>,
    pub system_program: Program<'info, System>,
}

#[derive(Accounts)]
pub struct MintTransfer<'info> {
    #[account(mut)]
    pub payer: Signer<'info>,
    #[account(mut, has_one = mint, has_one = config)]
    pub bridge: Box<Account<'info, Bridge>>,
    #[account(mut, has_one = bridge, has_one = recipient)]
    pub registration: Box<Account<'info, Registration>>,
    #[account(mut, has_one = bridge, close = certificate_payer)]
    pub certificate: Box<Account<'info, Certificate>>,
    /// CHECK: whoever paid for the certificate.
    #[account(mut, address = certificate.payer)]
    pub certificate_payer: UncheckedAccount<'info>,
    pub config: Box<Account<'info, Config>>,
    #[account(mut)]
    pub mint: Box<Account<'info, Mint>>,
    /// CHECK: checked by the controller, like the accounts below.
    pub chain: UncheckedAccount<'info>,
    /// CHECK: created by the controller.
    #[account(mut)]
    pub mint_record: UncheckedAccount<'info>,
    /// CHECK: created by the controller.
    #[account(mut)]
    pub burn_record: UncheckedAccount<'info>,
    /// CHECK: the registered recipient.
    pub recipient: UncheckedAccount<'info>,
    /// CHECK: checked by the controller.
    #[account(mut)]
    pub recipient_token: UncheckedAccount<'info>,
    /// CHECK: checked by the controller. Needed only while there is a bridge fee.
    #[account(mut)]
    pub treasury_token: Option<UncheckedAccount<'info>>,
    pub controller_program: Program<'info, XfnController>,
    pub token_program: Program<'info, Token>,
    pub system_program: Program<'info, System>,
}

#[derive(Accounts)]
#[instruction(transfer: Transfer)]
pub struct MintInherited<'info> {
    #[account(mut)]
    pub payer: Signer<'info>,
    #[account(mut, has_one = mint, has_one = config)]
    pub bridge: Box<Account<'info, Bridge>>,
    #[account(mut, has_one = bridge, close = certificate_payer)]
    pub certificate: Box<Account<'info, Certificate>>,
    /// CHECK: whoever paid for the certificate.
    #[account(mut, address = certificate.payer)]
    pub certificate_payer: UncheckedAccount<'info>,
    pub config: Box<Account<'info, Config>>,
    #[account(mut)]
    pub mint: Box<Account<'info, Mint>>,
    /// CHECK: checked by the controller, like the accounts below.
    pub chain: UncheckedAccount<'info>,
    /// CHECK: created by the controller.
    #[account(mut)]
    pub mint_record: UncheckedAccount<'info>,
    /// CHECK: created by the controller.
    #[account(mut)]
    pub burn_record: UncheckedAccount<'info>,
    /// CHECK: the recipient of the transfer.
    #[account(address = Pubkey::new_from_array(transfer.recipient) @ BridgeError::InvalidRecipient)]
    pub recipient: UncheckedAccount<'info>,
    /// CHECK: checked by the controller.
    #[account(mut)]
    pub recipient_token: UncheckedAccount<'info>,
    /// CHECK: checked by the controller. Needed only while there is a bridge fee.
    #[account(mut)]
    pub treasury_token: Option<UncheckedAccount<'info>>,
    pub controller_program: Program<'info, XfnController>,
    pub token_program: Program<'info, Token>,
    pub system_program: Program<'info, System>,
}

#[derive(Accounts)]
pub struct CancelRegistration<'info> {
    pub bridge: Box<Account<'info, Bridge>>,
    #[account(mut, has_one = bridge)]
    pub registration: Box<Account<'info, Registration>>,
    #[account(mut, has_one = bridge, close = certificate_payer)]
    pub certificate: Box<Account<'info, Certificate>>,
    /// CHECK: whoever paid for the certificate.
    #[account(mut, address = certificate.payer)]
    pub certificate_payer: UncheckedAccount<'info>,
}

#[derive(Accounts)]
#[instruction(proposal: Proposal)]
pub struct Propose<'info> {
    #[account(mut, address = bridge.admin @ BridgeError::NotAdmin)]
    pub admin: Signer<'info>,
    pub bridge: Box<Account<'info, Bridge>>,
    #[account(
        init_if_needed, payer = admin, space = 8 + Pending::INIT_SPACE,
        seeds = [b"proposal", bridge.key().as_ref(), proposal.slot().as_ref()], bump,
    )]
    pub pending: Box<Account<'info, Pending>>,
    pub system_program: Program<'info, System>,
}

#[derive(Accounts)]
pub struct Cancel<'info> {
    #[account(constraint = [bridge.admin, bridge.guardian].contains(&caller.key()) @ BridgeError::NotAdminOrGuardian)]
    pub caller: Signer<'info>,
    pub bridge: Box<Account<'info, Bridge>>,
    #[account(
        mut, close = payer,
        seeds = [b"proposal", bridge.key().as_ref(), pending.proposal.slot().as_ref()], bump = pending.bump,
    )]
    pub pending: Box<Account<'info, Pending>>,
    /// CHECK: whoever paid for the proposal.
    #[account(mut, address = pending.payer)]
    pub payer: UncheckedAccount<'info>,
}

#[derive(Accounts)]
pub struct Activate<'info> {
    #[account(mut)]
    pub bridge: Box<Account<'info, Bridge>>,
    #[account(
        mut, close = payer,
        seeds = [b"proposal", bridge.key().as_ref(), pending.proposal.slot().as_ref()], bump = pending.bump,
    )]
    pub pending: Box<Account<'info, Pending>>,
    /// CHECK: whoever paid for the proposal.
    #[account(mut, address = pending.payer)]
    pub payer: UncheckedAccount<'info>,
    /// Only for `Admin`.
    pub new_admin: Option<Signer<'info>>,
}

#[derive(Accounts)]
pub struct Administer<'info> {
    #[account(address = bridge.admin @ BridgeError::NotAdmin)]
    pub admin: Signer<'info>,
    #[account(mut)]
    pub bridge: Box<Account<'info, Bridge>>,
}

#[derive(Accounts)]
pub struct RecoverExcess<'info> {
    #[account(address = bridge.admin @ BridgeError::NotAdmin)]
    pub admin: Signer<'info>,
    #[account(has_one = mint)]
    pub bridge: Box<Account<'info, Bridge>>,
    pub mint: Box<Account<'info, Mint>>,
    #[account(mut, seeds = [b"vault", bridge.key().as_ref()], bump = bridge.vault_bump)]
    pub vault: Box<Account<'info, TokenAccount>>,
    #[account(mut, token::mint = mint)]
    pub recipient_token: Box<Account<'info, TokenAccount>>,
    pub token_program: Program<'info, Token>,
}
