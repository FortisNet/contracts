extern crate std;
use super::*;
use protocol::{EVM, RAW32};
use soroban_sdk::testutils::{storage::Persistent as _, Ledger as _};
use std::{panic::AssertUnwindSafe, vec::Vec as List};
use xfn_testkit::{account, asset, contract, Asset};

const XFN: u128 = 1_000_000;
const GENESIS: u128 = 10_000_000 * XFN;
const START: u64 = 1_800_000_000;
const DAY: u64 = 24 * 60 * 60;

struct World {
    env: Env,
    asset: Asset,
    admin: Address,
    controller: ControllerClient<'static>,
}

impl World {
    /// Deployed as on the network, up to and including the genesis mint.
    fn new() -> Self {
        let world = Self::before_genesis(GENESIS);
        world.controller.mint_genesis();
        world
    }

    fn before_genesis(genesis: u128) -> Self {
        let env = Env::default();
        env.ledger().set_timestamp(START);
        env.mock_all_auths();
        let asset = asset(&env, b"XFN\0");
        let admin = asset.holder(&env, 1);
        let id = env.register(Controller, (&admin, &asset.token, genesis));
        token::StellarAssetClient::new(&env, &asset.token).set_admin(&id);
        let controller = ControllerClient::new(&env, &id);
        World { env, asset, admin, controller }
    }

    /// With chain 1 registered and an appointed minter.
    fn with_bridge() -> (Self, Address) {
        let world = Self::new();
        let minter = contract(&world.env);
        world.controller.propose(&Proposal::Chain(1, EVM));
        world.controller.propose(&Proposal::BridgeMinter(minter.clone()));
        world.wait(2 * DAY);
        world.controller.activate(&Slot::Chain(1));
        world.controller.activate(&Slot::BridgeMinter);
        (world, minter)
    }

    fn wait(&self, seconds: u64) {
        self.env.ledger().set_timestamp(self.env.ledger().timestamp() + seconds);
    }
    /// Balance in protocol units; fails if it is not a whole number of them.
    fn balance(&self, who: &Address) -> u128 {
        let balance = token::TokenClient::new(&self.env, &self.asset.token).balance(who) as u128;
        assert_eq!(balance % STELLAR_UNITS, 0);
        balance / STELLAR_UNITS
    }
    fn hash(&self, n: u8) -> BytesN<32> {
        BytesN::from_array(&self.env, &[n; 32])
    }
    fn mint(&self, id: u8, burn: u8, to: &Address, amount: u128, minimum: u128) -> Result<(u128, u128), Error> {
        flat(self.controller.try_mint_for_bridge(&self.hash(id), &1, &self.hash(burn), &0, to, &amount, &minimum))
    }
}

type Tried<T, C> = Result<Result<T, C>, Result<soroban_sdk::Error, soroban_sdk::InvokeError>>;

/// The contract's own error, or a panic when the call failed in some other way.
fn flat<T, C>(result: Tried<T, C>) -> Result<T, Error> {
    match result {
        Ok(value) => Ok(value.unwrap_or_else(|_| panic!("bad return value"))),
        Err(Ok(error)) => Err(Error::try_from(error).unwrap_or_else(|_| panic!("foreign error {error:?}"))),
        Err(Err(error)) => panic!("{error:?}"),
    }
}

fn fails(call: impl FnOnce()) -> bool {
    std::panic::catch_unwind(AssertUnwindSafe(call)).is_err()
}

#[test]
fn genesis_is_minted_once_and_only_after_the_asset_is_handed_over() {
    let env = Env::default();
    env.mock_all_auths();
    let xfn = asset(&env, b"XFN\0");
    let admin = xfn.holder(&env, 1);
    let controller = ControllerClient::new(&env, &env.register(Controller, (&admin, &xfn.token, GENESIS)));
    assert_eq!(flat(controller.try_mint_genesis()), Err(Error::NotTokenAdmin));
    token::StellarAssetClient::new(&env, &xfn.token).set_admin(&controller.address);
    controller.mint_genesis();
    assert_eq!(token::TokenClient::new(&env, &xfn.token).balance(&admin), 100_000_000_000_000);
    assert_eq!(controller.supply(), GENESIS);
    assert_eq!(flat(controller.try_mint_genesis()), Err(Error::GenesisAlreadyMinted));
}

#[test]
fn genesis_waits_for_a_trustline() {
    let env = Env::default();
    env.mock_all_auths();
    let xfn = asset(&env, b"XFN\0");
    let admin = account(&env, 1);
    let controller = ControllerClient::new(&env, &env.register(Controller, (&admin, &xfn.token, GENESIS)));
    token::StellarAssetClient::new(&env, &xfn.token).set_admin(&controller.address);
    assert!(controller.try_mint_genesis().is_err());
    xfn.trust(&env, &admin, i64::MAX);
    controller.mint_genesis();
    assert_eq!(controller.supply(), GENESIS);
}

#[test]
fn deployment_refuses_another_asset_and_too_much_supply() {
    let env = Env::default();
    let (admin, wrong) = (account(&env, 1), asset(&env, b"XFM\0"));
    assert!(fails(|| drop(env.register(Controller, (&admin, &wrong.token, GENESIS)))));
    let xfn = asset(&env, b"XFN\0");
    assert!(fails(|| drop(env.register(Controller, (&admin, &xfn.token, MAX_SUPPLY + 1)))));
    env.register(Controller, (&admin, &xfn.token, MAX_SUPPLY));
}

#[test]
fn bridge_mints_and_burns() {
    let (w, minter) = World::with_bridge();
    let bob = w.asset.holder(&w.env, 2);
    assert_eq!(w.mint(1, 1, &bob, 5 * XFN, 5 * XFN), Ok((5 * XFN, 0)));
    assert_eq!((w.balance(&bob), w.controller.supply()), (5 * XFN, GENESIS + 5 * XFN));
    let record = w.controller.mint_record(&w.hash(1)).unwrap();
    assert_eq!((record.recipient, record.gross_amount, record.source_chain_id), (bob.clone(), 5 * XFN, 1));

    let token = token::TokenClient::new(&w.env, &w.asset.token);
    token.transfer(&bob, &w.controller.address, &(2 * XFN as i128 * 10));
    w.controller.burn_for_bridge(&w.hash(9), &1, &(2 * XFN));
    assert_eq!((w.balance(&w.controller.address), w.controller.supply()), (0, GENESIS + 3 * XFN));
    assert_eq!(flat(w.controller.try_burn_for_bridge(&w.hash(9), &2, &XFN)), Err(Error::ChainNotRegistered));
    assert_eq!(flat(w.controller.try_burn_for_bridge(&w.hash(9), &1, &0)), Err(Error::InvalidAmount));

    // Only the minter, and nobody once it is cleared.
    w.env.set_auths(&[]);
    assert!(fails(|| assert!(w.mint(2, 2, &bob, XFN, 0).is_ok())));
    assert!(w.controller.try_burn_for_bridge(&w.hash(9), &1, &XFN).is_err());
    w.env.mock_all_auths();
    assert_eq!(w.controller.config().bridge_minter, Some(minter));
    w.controller.clear_bridge_minter();
    assert_eq!(w.mint(2, 2, &bob, XFN, 0), Err(Error::NoBridgeMinter));
}

#[test]
fn a_burn_is_minted_once() {
    let (w, _) = World::with_bridge();
    let bob = w.asset.holder(&w.env, 2);
    w.mint(1, 1, &bob, XFN, 0).unwrap();
    assert_eq!(w.mint(1, 2, &bob, XFN, 0), Err(Error::TransferAlreadyMinted));
    assert_eq!(w.mint(2, 1, &bob, XFN, 0), Err(Error::SourceBurnAlreadyMinted));
    // The same transaction can hold another burn.
    w.controller.mint_for_bridge(&w.hash(2), &1, &w.hash(1), &1, &bob, &XFN, &0);
    assert_eq!(w.balance(&bob), 2 * XFN);
    // Replay protection must outlive any lease the network allows.
    w.env.as_contract(&w.controller.address, || {
        let storage = w.env.storage().persistent();
        assert_eq!(storage.get_ttl(&Key::Mint(w.hash(1))), w.env.storage().max_ttl());
    });
}

#[test]
fn mint_refuses_bad_input() {
    let (w, _) = World::with_bridge();
    let bob = w.asset.holder(&w.env, 2);
    let supply = w.controller.supply();
    assert_eq!(w.mint(1, 1, &bob, 0, 0), Err(Error::InvalidAmount));
    assert_eq!(w.mint(1, 1, &bob, DEFAULT_MAX_BRIDGE_MINT + 1, 0), Err(Error::AmountAboveLimit));
    assert_eq!(w.mint(0, 1, &bob, XFN, 0), Err(Error::InvalidEvidence));
    assert_eq!(w.mint(1, 0, &bob, XFN, 0), Err(Error::InvalidEvidence));
    assert_eq!(w.mint(1, 1, &bob, XFN, XFN + 1), Err(Error::MinimumNotMet));
    assert_eq!(w.mint(1, 1, &w.controller.address, XFN, 0), Err(Error::InvalidRecipient));
    assert_eq!(w.mint(1, 1, &w.asset.token, XFN, 0), Err(Error::InvalidRecipient));
    let unknown = w.controller.try_mint_for_bridge(&w.hash(1), &2, &w.hash(1), &0, &bob, &XFN, &0);
    assert_eq!(flat(unknown), Err(Error::ChainNotRegistered));
    assert_eq!(w.controller.supply(), supply);
}

#[test]
fn supply_never_passes_the_cap() {
    let (w, _) = World::with_bridge();
    let bob = w.asset.holder(&w.env, 2);
    w.controller.propose(&Proposal::MaxBridgeMint(MAX_SUPPLY));
    w.wait(2 * DAY);
    w.controller.activate(&Slot::MaxBridgeMint);
    assert_eq!(w.mint(1, 1, &bob, MAX_SUPPLY - GENESIS + 1, 0), Err(Error::CapExceeded));
    w.mint(1, 1, &bob, MAX_SUPPLY - GENESIS, 0).unwrap();
    assert_eq!(w.mint(2, 2, &bob, 1, 0), Err(Error::CapExceeded));
    assert_eq!(w.controller.supply(), MAX_SUPPLY);
}

#[test]
fn bridge_fee_goes_to_the_treasury() {
    let (w, _) = World::with_bridge();
    let (bob, treasury) = (w.asset.holder(&w.env, 2), w.asset.holder(&w.env, 3));
    assert_eq!(flat(w.controller.try_set_bridge_fee(&201, &Some(treasury.clone()))), Err(Error::FeeTooHigh));
    assert_eq!(flat(w.controller.try_set_bridge_fee(&1, &None)), Err(Error::TreasuryRequired));
    w.controller.set_bridge_fee(&200, &Some(treasury.clone()));
    assert_eq!(w.mint(1, 1, &bob, 100 * XFN, 99 * XFN), Err(Error::MinimumNotMet));
    assert_eq!(w.mint(1, 1, &bob, 100 * XFN, 98 * XFN), Ok((98 * XFN, 2 * XFN)));
    assert_eq!((w.balance(&bob), w.balance(&treasury)), (98 * XFN, 2 * XFN));
    // Rounded down, and the treasury pays nothing to itself.
    assert_eq!(w.mint(2, 2, &bob, 49, 0), Ok((49, 0)));
    assert_eq!(w.mint(3, 3, &treasury, 100 * XFN, 0), Ok((100 * XFN, 0)));
    assert_eq!(w.controller.supply(), GENESIS + 200 * XFN + 49);
}

#[test]
fn pausing_is_immediate_and_only_the_administrator_resumes() {
    let (w, _) = World::with_bridge();
    let (bob, pauser) = (w.asset.holder(&w.env, 2), account(&w.env, 3));
    assert_eq!(flat(w.controller.try_pause(&pauser)), Err(Error::NotAuthorizedRole));
    w.controller.set_pauser(&pauser);
    w.controller.pause(&pauser);
    assert_eq!(w.mint(1, 1, &bob, XFN, 0), Err(Error::BridgePaused));
    w.controller.unpause();
    assert_eq!(w.env.auths()[0].0, w.admin);
    w.mint(1, 1, &bob, XFN, 0).unwrap();
}

#[test]
fn proposals_wait_two_days_and_expire() {
    let w = World::new();
    let slot = Slot::Chain(1);
    w.controller.propose(&Proposal::Chain(1, EVM));
    w.wait(2 * DAY - 1);
    assert_eq!(flat(w.controller.try_activate(&slot)), Err(Error::ProposalNotReady));
    // Proposing again starts the wait again.
    w.controller.propose(&Proposal::Chain(1, EVM));
    w.wait(2 * DAY - 1);
    assert_eq!(flat(w.controller.try_activate(&slot)), Err(Error::ProposalNotReady));
    w.wait(7 * DAY + 2);
    assert_eq!(flat(w.controller.try_activate(&slot)), Err(Error::ProposalExpired));
    w.controller.propose(&Proposal::Chain(1, EVM));
    w.wait(9 * DAY);
    w.controller.activate(&slot);
    assert_eq!(w.controller.chain_type(&1), EVM);
    assert_eq!(flat(w.controller.try_activate(&slot)), Err(Error::NoSuchProposal));
    assert_eq!(flat(w.controller.try_propose(&Proposal::Chain(1, EVM))), Err(Error::ChainAlreadyRegistered));
}

#[test]
fn proposals_are_checked_and_can_be_cancelled() {
    let (w, minter) = World::with_bridge();
    let refused = |p: Proposal| flat(w.controller.try_propose(&p)).unwrap_err();
    for (id, kind) in [(0, EVM), (2, 0), (2, 4), (2, RAW32), (1 << 32, EVM)] {
        assert_eq!(refused(Proposal::Chain(id, kind)), Error::InvalidChain);
    }
    for p in [
        Proposal::Admin(w.admin.clone()),
        Proposal::Admin(minter.clone()),
        Proposal::BridgeMinter(minter),
        Proposal::BridgeMinter(w.admin.clone()),
        Proposal::BridgeMinter(account(&w.env, 5)),
        Proposal::BridgeMinter(w.controller.address.clone()),
        Proposal::MaxBridgeMint(DEFAULT_MAX_BRIDGE_MINT),
        Proposal::MaxBridgeMint(MAX_SUPPLY + 1),
    ] {
        assert_eq!(refused(p), Error::InvalidProposal);
    }
    let pauser = account(&w.env, 3);
    w.controller.set_pauser(&pauser);
    w.controller.propose(&Proposal::MaxBridgeMint(MAX_SUPPLY));
    let stranger = account(&w.env, 4);
    assert_eq!(flat(w.controller.try_cancel(&stranger, &Slot::MaxBridgeMint)), Err(Error::NotAuthorizedRole));
    w.controller.cancel(&pauser, &Slot::MaxBridgeMint);
    assert_eq!(w.controller.pending(&Slot::MaxBridgeMint), None);
    w.controller.lower_max_bridge_mint(&XFN);
    assert_eq!(flat(w.controller.try_lower_max_bridge_mint(&XFN)), Err(Error::InvalidAmount));
    assert_eq!(w.controller.config().max_bridge_mint, XFN);
}

#[test]
fn handover_leaves_the_old_administrator_nothing() {
    let w = World::new();
    let next = account(&w.env, 2);
    w.controller.propose(&Proposal::MaxBridgeMint(MAX_SUPPLY));
    w.controller.propose(&Proposal::Chain(1, EVM));
    w.controller.propose(&Proposal::Admin(next.clone()));
    w.wait(2 * DAY);
    w.env.set_auths(&[]);
    assert!(w.controller.try_activate(&Slot::Admin).is_err(), "the new administrator has to accept");
    w.env.mock_all_auths();
    w.controller.activate(&Slot::Admin);
    assert_eq!(w.env.auths()[0].0, next);
    let config = w.controller.config();
    assert_eq!((config.admin, config.pauser), (next.clone(), next));
    for slot in [Slot::MaxBridgeMint, Slot::Chain(1)] {
        assert_eq!(flat(w.controller.try_activate(&slot)), Err(Error::NoSuchProposal));
    }
    assert_eq!(flat(w.controller.try_pause(&w.admin)), Err(Error::NotAuthorizedRole));
}

#[test]
fn every_administrator_function_needs_the_administrator() {
    let (w, _) = World::with_bridge();
    let bob = w.asset.holder(&w.env, 2);
    let c = &w.controller;
    w.env.set_auths(&[]);
    let calls: List<bool> = std::vec![
        c.try_propose(&Proposal::MaxBridgeMint(MAX_SUPPLY)).is_err(),
        c.try_lower_max_bridge_mint(&1).is_err(),
        c.try_clear_bridge_minter().is_err(),
        c.try_set_bridge_fee(&1, &Some(bob.clone())).is_err(),
        c.try_set_pauser(&bob).is_err(),
        c.try_pause(&w.admin).is_err(),
        c.try_unpause().is_err(),
        c.try_cancel(&w.admin, &Slot::Admin).is_err(),
        c.try_recover(&w.asset.token, &bob, &1).is_err(),
    ];
    assert!(calls.iter().all(|refused| *refused), "{calls:?}");
}

#[test]
fn recovers_tokens_sent_by_mistake() {
    let w = World::new();
    let bob = w.asset.holder(&w.env, 2);
    token::TokenClient::new(&w.env, &w.asset.token).transfer(&w.admin, &w.controller.address, &70);
    w.controller.recover(&w.asset.token, &bob, &70);
    assert_eq!(w.balance(&bob), 7);
}
