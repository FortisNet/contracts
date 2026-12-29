//! Controls XFN on Solana.
//!
//! XFN is an SPL token, so every wallet and exchange supports it. `initialize` takes over the token's mint authority,
//! which leaves this program as the only way to create XFN. The rules are those of `FortisNetToken` on EVM chains: one
//! genesis mint, then only the appointed bridge can mint, sensitive changes wait two days, and one source burn is
//! minted once. The token has no freeze authority, so nobody can freeze or take XFN.
//!
//! Every account here is derived from the token's address, so one token has exactly one configuration. Nothing can be
//! done with a token before its own mint authority hands it over, so nobody else can set it up first.
//!
//! The program is deployed without an upgrade authority. Records of mints are kept for good.
use anchor_lang::{prelude::*, system_program};
use anchor_spl::{
    associated_token::get_associated_token_address,
    token::{self, spl_token::instruction::AuthorityType, Burn, Mint, MintTo, SetAuthority, Token, TokenAccount},
};
use xfn_protocol::{
    now, sha256, CONFIG_DELAY, DECIMALS, EVM, FIRST_ASSIGNED_CHAIN_ID, MAX_SUPPLY, PROPOSAL_WINDOW, TAGGED20,
    UNREGISTERED,
};

declare_id!("9nLQtYHMWZPQa54teEjjgPujiP5METteKKxtrWZDUQjW");

/// Highest bridge fee: 2%.
pub const MAX_FEE_BPS: u16 = 200;
/// Largest single bridge mint until governance changes it: 1,000,000 XFN.
pub const DEFAULT_MAX_BRIDGE_MINT: u64 = 1_000_000 * 1_000_000;

#[error_code]
pub enum ControllerError {
    #[msg("The token must have 6 decimals, no supply and no freeze authority")]
    InvalidToken,
    #[msg("More than 2,000,000,000 XFN")]
    CapExceeded,
    #[msg("Invalid amount")]
    InvalidAmount,
    #[msg("Invalid evidence")]
    InvalidEvidence,
    #[msg("Bridge mints are paused")]
    BridgePaused,
    #[msg("The amount is above the limit for one bridge mint")]
    AmountAboveLimit,
    #[msg("The recipient would get less than the minimum")]
    MinimumNotMet,
    #[msg("The bridge fee is at most 2%")]
    FeeTooHigh,
    #[msg("A bridge fee needs a treasury with a token account")]
    TreasuryRequired,
    #[msg("Only the administrator")]
    NotAdmin,
    #[msg("Only the administrator or the pauser")]
    NotAdminOrPauser,
    #[msg("Only the bridge")]
    NotBridge,
    #[msg("No bridge is appointed")]
    NoBridgeMinter,
    #[msg("Invalid chain")]
    InvalidChain,
    #[msg("Invalid proposal")]
    InvalidProposal,
    #[msg("The proposal belongs to an earlier administrator")]
    ProposalVoid,
    #[msg("The proposal has to wait two days")]
    ProposalNotReady,
    #[msg("The proposal expired")]
    ProposalExpired,
}

/// A change that must be announced two days before it takes effect.
#[derive(AnchorSerialize, AnchorDeserialize, InitSpace, Clone, Debug, PartialEq, Eq)]
pub enum Proposal {
    /// Hand the administration over. The new administrator activates it, which proves it can sign.
    Admin(Pubkey),
    /// The bridge account that may mint and burn.
    BridgeMinter(Pubkey),
    /// A higher limit for one bridge mint.
    MaxBridgeMint(u64),
    /// Register a counterpart chain with its account layout. Permanent.
    Chain { id: u64, kind: u8 },
}

impl Proposal {
    /// One proposal of each kind can wait at a time, and one for each chain.
    pub fn slot(&self) -> [u8; 9] {
        let (kind, id) = match self {
            Proposal::Admin(_) => (0, 0),
            Proposal::BridgeMinter(_) => (1, 0),
            Proposal::MaxBridgeMint(_) => (2, 0),
            Proposal::Chain { id, .. } => (3, *id),
        };
        let mut slot = [kind; 9];
        slot[1..].copy_from_slice(&id.to_le_bytes());
        slot
    }
}

/// Seeds: `config`, token.
#[account]
#[derive(InitSpace)]
pub struct Config {
    pub mint: Pubkey,
    pub admin: Pubkey,
    /// May pause the bridge and cancel proposals. Can never unpause or change anything.
    pub pauser: Pubkey,
    /// Zero while no bridge is appointed.
    pub bridge_minter: Pubkey,
    /// Zero, or the wallet that receives the bridge fee.
    pub treasury: Pubkey,
    pub max_bridge_mint: u64,
    pub bridge_fee_bps: u16,
    pub paused: bool,
    /// Counts handovers. A proposal of an earlier administrator is void.
    pub proposal_epoch: u64,
    pub bump: u8,
}

/// Seeds: `proposal`, config, slot.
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

/// Seeds: `chain`, config, chain ID. It exists only for a registered chain.
#[account]
#[derive(InitSpace)]
pub struct Chain {
    pub id: u64,
    /// Account layout; see `ChainTypes.sol`.
    pub kind: u8,
    pub bump: u8,
}

/// Seeds: `mint`, config, transfer ID.
#[account]
#[derive(InitSpace)]
pub struct MintRecord {
    pub source_chain_id: u64,
    pub source_burn_reference: [u8; 32],
    pub source_burn_index: u32,
    pub recipient: Pubkey,
    pub gross_amount: u64,
    pub recipient_amount: u64,
}

/// Seeds: `burn`, config, `source_burn_id`. Its existence is what stops a second mint for one source burn.
#[account]
#[derive(InitSpace)]
pub struct BurnRecord {
    pub transfer_id: [u8; 32],
}

/// `FortisNetToken.computeSourceBurnId` identifies a burn by the same three values.
pub fn source_burn_id(chain_id: u64, reference: &[u8; 32], index: u32) -> [u8; 32] {
    sha256(&[&chain_id.to_be_bytes(), reference, &index.to_be_bytes()])
}

#[event]
pub struct GenesisMint {
    pub mint: Pubkey,
    pub recipient: Pubkey,
    pub amount: u64,
}
#[event]
pub struct BridgeMint {
    pub transfer_id: [u8; 32],
    pub source_chain_id: u64,
    pub recipient: Pubkey,
    pub source_burn_reference: [u8; 32],
    pub source_burn_index: u32,
    pub gross_amount: u64,
    pub recipient_amount: u64,
}
#[event]
pub struct BridgeBurn {
    pub transfer_id: [u8; 32],
    pub destination_chain_id: u64,
    pub amount: u64,
}
#[event]
pub struct Proposed {
    pub proposal: Proposal,
    pub ready_at: u64,
}
#[event]
pub struct ProposalCancelled {
    pub proposal: Proposal,
}
#[event]
pub struct Activated {
    pub proposal: Proposal,
}
/// The settings after an immediate change by the administrator or the pauser.
#[event]
pub struct ConfigChanged {
    pub pauser: Pubkey,
    pub bridge_minter: Pubkey,
    pub treasury: Pubkey,
    pub max_bridge_mint: u64,
    pub bridge_fee_bps: u16,
    pub paused: bool,
}

/// What the recipient and the treasury got from a bridge mint.
#[derive(AnchorSerialize, AnchorDeserialize, Clone, Copy, Debug, PartialEq, Eq)]
pub struct Minted {
    pub recipient_amount: u64,
    pub fee_amount: u64,
}

#[program]
pub mod xfn_controller {
    use super::*;

    /// Take over the mint authority of a new token and mint its genesis supply to the administrator, once, in one step.
    /// `admin` should be a multisig.
    pub fn initialize(ctx: Context<Initialize>, genesis_supply: u64) -> Result<()> {
        require!(genesis_supply <= MAX_SUPPLY, ControllerError::CapExceeded);
        let a = &ctx.accounts;
        token::set_authority(
            CpiContext::new(
                token::ID,
                SetAuthority {
                    current_authority: a.mint_authority.to_account_info(),
                    account_or_mint: a.mint.to_account_info(),
                },
            ),
            AuthorityType::MintTokens,
            Some(a.config.key()),
        )?;
        ctx.accounts.config.set_inner(Config {
            mint: ctx.accounts.mint.key(),
            admin: ctx.accounts.admin.key(),
            pauser: ctx.accounts.admin.key(),
            bridge_minter: Pubkey::default(),
            treasury: Pubkey::default(),
            max_bridge_mint: DEFAULT_MAX_BRIDGE_MINT,
            bridge_fee_bps: 0,
            paused: false,
            proposal_epoch: 0,
            bump: ctx.bumps.config,
        });
        let a = &ctx.accounts;
        mint_to(&a.config, &a.mint, &a.admin_token, genesis_supply)?;
        emit!(GenesisMint { mint: a.mint.key(), recipient: a.admin.key(), amount: genesis_supply });
        Ok(())
    }

    // -------------------------------------------------------- bridge

    /// Mint XFN that was burned on another chain. Bridge only.
    pub fn mint_for_bridge(
        ctx: Context<MintForBridge>,
        transfer_id: [u8; 32],
        source_chain_id: u64,
        source_burn_reference: [u8; 32],
        source_burn_index: u32,
        gross_amount: u64,
        minimum_recipient_amount: u64,
    ) -> Result<Minted> {
        let config = &ctx.accounts.config;
        require!(!config.paused, ControllerError::BridgePaused);
        require!(gross_amount > 0, ControllerError::InvalidAmount);
        require!(gross_amount <= config.max_bridge_mint, ControllerError::AmountAboveLimit);
        require!(transfer_id != [0; 32] && source_burn_reference != [0; 32], ControllerError::InvalidEvidence);
        // The token itself knows its supply. XFN that holders burn makes room for as much again.
        let room = MAX_SUPPLY.checked_sub(ctx.accounts.mint.supply).ok_or(ControllerError::CapExceeded)?;
        require!(gross_amount <= room, ControllerError::CapExceeded);

        // The treasury pays no fee to itself. A non-zero fee always comes with a treasury.
        let recipient = ctx.accounts.recipient.key();
        let fee_amount = if recipient == config.treasury {
            0
        } else {
            // An amount is at most 2 * 10^15, so this cannot overflow.
            gross_amount * u64::from(config.bridge_fee_bps) / 10_000
        };
        let recipient_amount = gross_amount - fee_amount;
        require!(recipient_amount >= minimum_recipient_amount, ControllerError::MinimumNotMet);

        // Creating these two accounts fails if the transfer or the burn was minted before.
        ctx.accounts.mint_record.set_inner(MintRecord {
            source_chain_id,
            source_burn_reference,
            source_burn_index,
            recipient,
            gross_amount,
            recipient_amount,
        });
        ctx.accounts.burn_record.transfer_id = transfer_id;

        let a = &ctx.accounts;
        mint_to(&a.config, &a.mint, &a.recipient_token, recipient_amount)?;
        if fee_amount > 0 {
            let treasury_token = a.treasury_token.as_ref().ok_or(ControllerError::TreasuryRequired)?;
            mint_to(&a.config, &a.mint, treasury_token, fee_amount)?;
        }
        emit!(BridgeMint {
            transfer_id,
            source_chain_id,
            recipient,
            source_burn_reference,
            source_burn_index,
            gross_amount,
            recipient_amount,
        });
        Ok(Minted { recipient_amount, fee_amount })
    }

    /// Burn XFN of the bridge, for a transfer to another chain. Bridge only. Returns the supply after it.
    pub fn burn_for_bridge(
        ctx: Context<BurnForBridge>,
        transfer_id: [u8; 32],
        destination_chain_id: u64,
        amount: u64,
    ) -> Result<u64> {
        require!(amount > 0, ControllerError::InvalidAmount);
        let a = &ctx.accounts;
        token::burn(
            CpiContext::new(
                token::ID,
                Burn {
                    mint: a.mint.to_account_info(),
                    from: a.source.to_account_info(),
                    authority: a.bridge.to_account_info(),
                },
            ),
            amount,
        )?;
        emit!(BridgeBurn { transfer_id, destination_chain_id, amount });
        ctx.accounts.mint.reload()?;
        Ok(ctx.accounts.mint.supply)
    }

    // -------------------------------------------------------- governance

    /// Announce a sensitive change. Administrator only. Replaces a waiting proposal of the same kind.
    pub fn propose(ctx: Context<Propose>, proposal: Proposal) -> Result<()> {
        let config = &ctx.accounts.config;
        match &proposal {
            Proposal::Admin(admin) => require!(
                *admin != config.admin && *admin != config.bridge_minter && *admin != Pubkey::default(),
                ControllerError::InvalidProposal
            ),
            Proposal::BridgeMinter(minter) => {
                require!(*minter != config.admin && *minter != config.bridge_minter, ControllerError::InvalidProposal);
                // A wallet as minter would put the power to mint in one key. A wallet belongs to the system program.
                let account = ctx.accounts.minter.as_ref().ok_or(ControllerError::InvalidProposal)?;
                require!(
                    account.key() == *minter && *account.owner != system_program::ID && !account.executable,
                    ControllerError::InvalidProposal
                );
            }
            Proposal::MaxBridgeMint(limit) => {
                require!(*limit > config.max_bridge_mint && *limit <= MAX_SUPPLY, ControllerError::InvalidProposal)
            }
            // IDs from 2^32 up are assigned by governance, to chains that are not EVM chains.
            Proposal::Chain { id, kind } => require!(
                *id != 0
                    && *kind != UNREGISTERED
                    && *kind <= TAGGED20
                    && (*id < FIRST_ASSIGNED_CHAIN_ID) == (*kind == EVM),
                ControllerError::InvalidChain
            ),
        }
        let ready_at = now()? + CONFIG_DELAY;
        let epoch = config.proposal_epoch;
        let pending = &mut ctx.accounts.pending;
        // Whoever paid for the account of an earlier proposal keeps the claim to its rent.
        let payer = if pending.payer == Pubkey::default() { ctx.accounts.admin.key() } else { pending.payer };
        pending.set_inner(Pending { proposal: proposal.clone(), ready_at, epoch, payer, bump: ctx.bumps.pending });
        emit!(Proposed { proposal, ready_at });
        Ok(())
    }

    /// Withdraw a proposal. Administrator or pauser: cancelling only takes away something that was never granted.
    pub fn cancel(ctx: Context<Cancel>) -> Result<()> {
        emit!(ProposalCancelled { proposal: ctx.accounts.pending.proposal.clone() });
        Ok(())
    }

    /// Carry out a proposal between two and nine days after it was made. Anyone may call it, except that a new
    /// administrator has to accept in person.
    pub fn activate(ctx: Context<Activate>) -> Result<()> {
        let config = &mut ctx.accounts.config;
        let pending = &ctx.accounts.pending;
        check_ready(config, pending)?;
        match pending.proposal {
            Proposal::Admin(admin) => {
                let signer = ctx.accounts.new_admin.as_ref().ok_or(ControllerError::NotAdmin)?;
                require_keys_eq!(signer.key(), admin, ControllerError::NotAdmin);
                require!(admin != config.bridge_minter, ControllerError::InvalidProposal);
                // The old administrator keeps nothing: not the pause role, nor changes it had announced.
                if config.pauser == config.admin {
                    config.pauser = admin;
                }
                config.admin = admin;
                config.proposal_epoch += 1;
            }
            Proposal::BridgeMinter(minter) => {
                require!(minter != config.admin, ControllerError::InvalidProposal);
                config.bridge_minter = minter;
            }
            Proposal::MaxBridgeMint(limit) => config.max_bridge_mint = limit,
            // See `activate_chain`.
            Proposal::Chain { .. } => return err!(ControllerError::InvalidProposal),
        }
        emit!(Activated { proposal: pending.proposal.clone() });
        Ok(())
    }

    /// `activate` for a new chain, which needs an account of its own. Fails if the chain is registered.
    pub fn activate_chain(ctx: Context<ActivateChain>, chain_id: u64) -> Result<()> {
        let pending = &ctx.accounts.pending;
        check_ready(&ctx.accounts.config, pending)?;
        let Proposal::Chain { id, kind } = pending.proposal else { return err!(ControllerError::InvalidProposal) };
        require!(id == chain_id, ControllerError::InvalidProposal);
        ctx.accounts.chain.set_inner(Chain { id, kind, bump: ctx.bumps.chain });
        emit!(Activated { proposal: pending.proposal.clone() });
        Ok(())
    }

    /// Lower the limit for one bridge mint at once. Raising it takes a proposal. Administrator only.
    pub fn lower_max_bridge_mint(ctx: Context<Administer>, limit: u64) -> Result<()> {
        let config = &mut ctx.accounts.config;
        require!(limit > 0 && limit < config.max_bridge_mint, ControllerError::InvalidAmount);
        config.max_bridge_mint = limit;
        changed(config)
    }

    /// Stop the bridge from minting and burning at once. Administrator only.
    pub fn clear_bridge_minter(ctx: Context<Administer>) -> Result<()> {
        let config = &mut ctx.accounts.config;
        require!(config.bridge_minter != Pubkey::default(), ControllerError::NoBridgeMinter);
        config.bridge_minter = Pubkey::default();
        changed(config)
    }

    /// Set the fee on bridge mints, in basis points, and the wallet that receives it. Administrator only. The wallet's
    /// associated token account must exist while the fee is not zero, or bridge mints fail until it does.
    pub fn set_bridge_fee(ctx: Context<SetBridgeFee>, fee_bps: u16, treasury: Pubkey) -> Result<()> {
        let config = &mut ctx.accounts.config;
        require!(fee_bps <= MAX_FEE_BPS, ControllerError::FeeTooHigh);
        if fee_bps > 0 {
            let account = ctx.accounts.treasury_token.as_ref().ok_or(ControllerError::TreasuryRequired)?;
            require!(
                account.key() == get_associated_token_address(&treasury, &config.mint) && account.owner == treasury,
                ControllerError::TreasuryRequired
            );
        }
        config.bridge_fee_bps = fee_bps;
        config.treasury = treasury;
        changed(config)
    }

    /// Appoint who else may pause the bridge and cancel proposals. Administrator only.
    pub fn set_pauser(ctx: Context<Administer>, pauser: Pubkey) -> Result<()> {
        ctx.accounts.config.pauser = pauser;
        changed(&ctx.accounts.config)
    }

    /// Stop bridge mints. Administrator or pauser.
    pub fn pause(ctx: Context<Pause>) -> Result<()> {
        ctx.accounts.config.paused = true;
        changed(&ctx.accounts.config)
    }

    /// Allow bridge mints again. Administrator only.
    pub fn unpause(ctx: Context<Administer>) -> Result<()> {
        ctx.accounts.config.paused = false;
        changed(&ctx.accounts.config)
    }
}

fn changed(config: &Config) -> Result<()> {
    emit!(ConfigChanged {
        pauser: config.pauser,
        bridge_minter: config.bridge_minter,
        treasury: config.treasury,
        max_bridge_mint: config.max_bridge_mint,
        bridge_fee_bps: config.bridge_fee_bps,
        paused: config.paused,
    });
    Ok(())
}

fn check_ready(config: &Config, pending: &Pending) -> Result<()> {
    let now = now()?;
    require!(pending.epoch == config.proposal_epoch, ControllerError::ProposalVoid);
    require!(now >= pending.ready_at, ControllerError::ProposalNotReady);
    require!(now <= pending.ready_at + PROPOSAL_WINDOW, ControllerError::ProposalExpired);
    Ok(())
}

fn mint_to<'info>(
    config: &Account<'info, Config>,
    mint: &Account<'info, Mint>,
    to: &Account<'info, TokenAccount>,
    amount: u64,
) -> Result<()> {
    let accounts =
        MintTo { mint: mint.to_account_info(), to: to.to_account_info(), authority: config.to_account_info() };
    let seeds: &[&[u8]] = &[b"config", config.mint.as_ref(), &[config.bump]];
    token::mint_to(CpiContext::new_with_signer(token::ID, accounts, &[seeds]), amount)
}

// ---------------------------------------------------------------- accounts

#[derive(Accounts)]
pub struct Initialize<'info> {
    #[account(mut)]
    pub payer: Signer<'info>,
    /// Whoever can mint the token so far, for the last time.
    pub mint_authority: Signer<'info>,
    /// CHECK: any address; the deployment script checks what it is.
    #[account(constraint = admin.key() != Pubkey::default() @ ControllerError::NotAdmin)]
    pub admin: UncheckedAccount<'info>,
    #[account(
        mut,
        constraint = mint.decimals == DECIMALS && mint.supply == 0 && mint.freeze_authority.is_none()
            @ ControllerError::InvalidToken,
    )]
    pub mint: Box<Account<'info, Mint>>,
    #[account(init, payer = payer, space = 8 + Config::INIT_SPACE, seeds = [b"config", mint.key().as_ref()], bump)]
    pub config: Box<Account<'info, Config>>,
    #[account(mut, associated_token::mint = mint, associated_token::authority = admin)]
    pub admin_token: Box<Account<'info, TokenAccount>>,
    pub token_program: Program<'info, Token>,
    pub system_program: Program<'info, System>,
}

#[derive(Accounts)]
#[instruction(transfer_id: [u8; 32], source_chain_id: u64, source_burn_reference: [u8; 32], source_burn_index: u32)]
pub struct MintForBridge<'info> {
    #[account(mut)]
    pub payer: Signer<'info>,
    #[account(address = config.bridge_minter @ ControllerError::NotBridge)]
    pub bridge: Signer<'info>,
    #[account(seeds = [b"config", config.mint.as_ref()], bump = config.bump)]
    pub config: Box<Account<'info, Config>>,
    #[account(mut, address = config.mint)]
    pub mint: Box<Account<'info, Mint>>,
    /// Exists only if the chain is registered.
    #[account(seeds = [b"chain", config.key().as_ref(), &source_chain_id.to_le_bytes()], bump = chain.bump)]
    pub chain: Box<Account<'info, Chain>>,
    #[account(
        init, payer = payer, space = 8 + MintRecord::INIT_SPACE,
        seeds = [b"mint", config.key().as_ref(), transfer_id.as_ref()], bump,
    )]
    pub mint_record: Box<Account<'info, MintRecord>>,
    #[account(
        init, payer = payer, space = 8 + BurnRecord::INIT_SPACE,
        seeds = [
            b"burn", config.key().as_ref(),
            source_burn_id(source_chain_id, &source_burn_reference, source_burn_index).as_ref(),
        ],
        bump,
    )]
    pub burn_record: Box<Account<'info, BurnRecord>>,
    /// CHECK: the wallet; its token account is checked against it.
    pub recipient: UncheckedAccount<'info>,
    #[account(mut, associated_token::mint = mint, associated_token::authority = recipient)]
    pub recipient_token: Box<Account<'info, TokenAccount>>,
    /// Needed only while there is a bridge fee.
    #[account(
        mut,
        address = get_associated_token_address(&config.treasury, &config.mint) @ ControllerError::TreasuryRequired,
        token::authority = config.treasury,
    )]
    pub treasury_token: Option<Box<Account<'info, TokenAccount>>>,
    pub token_program: Program<'info, Token>,
    pub system_program: Program<'info, System>,
}

#[derive(Accounts)]
#[instruction(transfer_id: [u8; 32], destination_chain_id: u64)]
pub struct BurnForBridge<'info> {
    #[account(address = config.bridge_minter @ ControllerError::NotBridge)]
    pub bridge: Signer<'info>,
    #[account(seeds = [b"config", config.mint.as_ref()], bump = config.bump)]
    pub config: Box<Account<'info, Config>>,
    #[account(mut, address = config.mint)]
    pub mint: Box<Account<'info, Mint>>,
    #[account(seeds = [b"chain", config.key().as_ref(), &destination_chain_id.to_le_bytes()], bump = chain.bump)]
    pub chain: Box<Account<'info, Chain>>,
    #[account(mut, token::mint = mint, token::authority = bridge)]
    pub source: Box<Account<'info, TokenAccount>>,
    pub token_program: Program<'info, Token>,
}

#[derive(Accounts)]
#[instruction(proposal: Proposal)]
pub struct Propose<'info> {
    #[account(mut, address = config.admin @ ControllerError::NotAdmin)]
    pub admin: Signer<'info>,
    #[account(seeds = [b"config", config.mint.as_ref()], bump = config.bump)]
    pub config: Box<Account<'info, Config>>,
    #[account(
        init_if_needed, payer = admin, space = 8 + Pending::INIT_SPACE,
        seeds = [b"proposal", config.key().as_ref(), proposal.slot().as_ref()], bump,
    )]
    pub pending: Box<Account<'info, Pending>>,
    /// CHECK: only for `BridgeMinter`, to see that the proposed account belongs to a program.
    pub minter: Option<UncheckedAccount<'info>>,
    pub system_program: Program<'info, System>,
}

#[derive(Accounts)]
pub struct Cancel<'info> {
    #[account(constraint = [config.admin, config.pauser].contains(&caller.key()) @ ControllerError::NotAdminOrPauser)]
    pub caller: Signer<'info>,
    #[account(seeds = [b"config", config.mint.as_ref()], bump = config.bump)]
    pub config: Box<Account<'info, Config>>,
    #[account(
        mut, close = payer,
        seeds = [b"proposal", config.key().as_ref(), pending.proposal.slot().as_ref()], bump = pending.bump,
    )]
    pub pending: Box<Account<'info, Pending>>,
    /// CHECK: whoever paid for the proposal.
    #[account(mut, address = pending.payer)]
    pub payer: UncheckedAccount<'info>,
}

#[derive(Accounts)]
pub struct Activate<'info> {
    #[account(mut, seeds = [b"config", config.mint.as_ref()], bump = config.bump)]
    pub config: Box<Account<'info, Config>>,
    #[account(
        mut, close = payer,
        seeds = [b"proposal", config.key().as_ref(), pending.proposal.slot().as_ref()], bump = pending.bump,
    )]
    pub pending: Box<Account<'info, Pending>>,
    /// CHECK: whoever paid for the proposal.
    #[account(mut, address = pending.payer)]
    pub payer: UncheckedAccount<'info>,
    /// Only for `Admin`.
    pub new_admin: Option<Signer<'info>>,
}

#[derive(Accounts)]
#[instruction(chain_id: u64)]
pub struct ActivateChain<'info> {
    #[account(mut)]
    pub caller: Signer<'info>,
    #[account(seeds = [b"config", config.mint.as_ref()], bump = config.bump)]
    pub config: Box<Account<'info, Config>>,
    #[account(
        mut, close = payer,
        seeds = [b"proposal", config.key().as_ref(), pending.proposal.slot().as_ref()], bump = pending.bump,
    )]
    pub pending: Box<Account<'info, Pending>>,
    /// CHECK: whoever paid for the proposal.
    #[account(mut, address = pending.payer)]
    pub payer: UncheckedAccount<'info>,
    #[account(
        init, payer = caller, space = 8 + Chain::INIT_SPACE,
        seeds = [b"chain", config.key().as_ref(), &chain_id.to_le_bytes()], bump,
    )]
    pub chain: Box<Account<'info, Chain>>,
    pub system_program: Program<'info, System>,
}

#[derive(Accounts)]
pub struct Administer<'info> {
    #[account(address = config.admin @ ControllerError::NotAdmin)]
    pub admin: Signer<'info>,
    #[account(mut, seeds = [b"config", config.mint.as_ref()], bump = config.bump)]
    pub config: Box<Account<'info, Config>>,
}

#[derive(Accounts)]
pub struct Pause<'info> {
    #[account(constraint = [config.admin, config.pauser].contains(&caller.key()) @ ControllerError::NotAdminOrPauser)]
    pub caller: Signer<'info>,
    #[account(mut, seeds = [b"config", config.mint.as_ref()], bump = config.bump)]
    pub config: Box<Account<'info, Config>>,
}

#[derive(Accounts)]
pub struct SetBridgeFee<'info> {
    #[account(address = config.admin @ ControllerError::NotAdmin)]
    pub admin: Signer<'info>,
    #[account(mut, seeds = [b"config", config.mint.as_ref()], bump = config.bump)]
    pub config: Box<Account<'info, Config>>,
    /// The treasury's associated token account. Needed only for a fee above zero.
    #[account(token::mint = config.mint)]
    pub treasury_token: Option<Box<Account<'info, TokenAccount>>>,
}
