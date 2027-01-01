extern crate std;
use super::*;
use k256::ecdsa::SigningKey;
use protocol::EVM;
use soroban_sdk::{
    testutils::{Address as _, Ledger as _},
    Bytes,
};
use std::vec::Vec as List;
use xfn_controller::{
    Controller, ControllerClient as Governance, Error as ControllerError, Proposal as ControllerProposal,
    Slot as ControllerSlot, DEFAULT_MAX_BRIDGE_MINT,
};
use xfn_testkit::{account, asset, Asset};

const XFN: u128 = 1_000_000;
const GENESIS: u128 = 10_000_000 * XFN;
const LOCAL: u64 = (1 << 32) + 148;
const REMOTE: u64 = 1;
const START: u64 = 1_800_000_000;
const HOUR: u64 = 3600;
const DAY: u64 = 24 * HOUR;

struct World {
    env: Env,
    asset: Asset,
    admin: Address,
    controller: Governance<'static>,
    bridge: BridgeClient<'static>,
    alice: Address,
}

/// Three validators in each group; two of each must sign.
fn key(group: char, n: u8) -> SigningKey {
    SigningKey::from_slice(&[if group == 'a' { n } else { 16 + n }; 32]).unwrap()
}

fn address_of(env: &Env, key: &SigningKey) -> BytesN<20> {
    let point = key.verifying_key().to_encoded_point(false);
    let hash = env.crypto().keccak256(&Bytes::from_slice(env, &point.as_bytes()[1..])).to_array();
    BytesN::from_array(env, hash[12..].try_into().unwrap())
}

fn group(env: &Env, name: char) -> Vec<BytesN<20>> {
    Vec::from_iter(env, (1..=3).map(|n| address_of(env, &key(name, n))))
}

fn validators(env: &Env) -> Validators {
    Validators { group_a: group(env, 'a'), group_b: group(env, 'b'), quorum_a: 2, quorum_b: 2 }
}

impl World {
    fn new() -> Self {
        let env = Env::default();
        env.ledger().set_timestamp(START);
        env.mock_all_auths();
        let asset = asset(&env, b"XFN\0");
        let admin = asset.holder(&env, 1);
        let controller = Governance::new(&env, &env.register(Controller, (&admin, &asset.token, GENESIS)));
        token::StellarAssetClient::new(&env, &asset.token).set_admin(&controller.address);
        controller.mint_genesis();
        let bridge = BridgeClient::new(
            &env,
            &env.register(Bridge, (&admin, &controller.address, LOCAL, REMOTE, validators(&env), None::<Predecessor>)),
        );
        controller.propose(&ControllerProposal::Chain(REMOTE, EVM));
        controller.propose(&ControllerProposal::BridgeMinter(bridge.address.clone()));
        env.ledger().set_timestamp(START + 2 * DAY);
        controller.activate(&ControllerSlot::Chain(REMOTE));
        controller.activate(&ControllerSlot::BridgeMinter);
        let alice = asset.holder(&env, 2);
        token::TokenClient::new(&env, &asset.token).transfer(&admin, &alice, &(1_000 * XFN as i128 * 10));
        let world = World { env, asset, admin, controller, bridge, alice };
        world.bridge.set_counterpart(&world.evm(0xb1), &world.evm(0x70));
        world
    }

    fn now(&self) -> u64 {
        self.env.ledger().timestamp()
    }
    /// Names the treasury and raises the bridge fee, which takes two days.
    fn raise_fee(&self, fee_bps: u32, treasury: &Address) {
        self.controller.set_bridge_fee(&self.controller.config().bridge_fee_bps, &Some(treasury.clone()));
        self.controller.propose(&ControllerProposal::BridgeFee(fee_bps));
        self.wait(2 * DAY);
        self.controller.activate(&ControllerSlot::BridgeFee);
    }
    fn wait(&self, seconds: u64) {
        self.env.ledger().set_timestamp(self.now() + seconds);
    }
    fn evm(&self, last: u8) -> BytesN<32> {
        let mut bytes = [0; 32];
        bytes[31] = last;
        BytesN::from_array(&self.env, &bytes)
    }
    fn secret(&self) -> BytesN<32> {
        BytesN::from_array(&self.env, &[0x5e; 32])
    }
    fn hashlock(&self) -> BytesN<32> {
        self.env.crypto().sha256(self.secret().as_ref()).to_bytes()
    }
    fn receipt(&self, n: u8) -> Receipt {
        let hash = BytesN::from_array(&self.env, &[n; 32]);
        Receipt { transaction_reference: hash.clone(), index: 3, block_number: 100, block_hash: hash }
    }
    fn balance(&self, who: &Address) -> u128 {
        token::TokenClient::new(&self.env, &self.asset.token).balance(who) as u128 / STELLAR_UNITS
    }

    fn sign(&self, stage: Stage, id: &BytesN<32>, evidence: &BytesN<32>, a: &[u8], b: &[u8]) -> Certificate {
        self.sign_as(stage, id, evidence, a, b, self.bridge.config().epoch, self.now() + HOUR)
    }

    /// Signs like the validator service, from the listed validators of each group, ordered by address.
    #[allow(clippy::too_many_arguments)]
    fn sign_as(
        &self,
        stage: Stage,
        id: &BytesN<32>,
        evidence: &BytesN<32>,
        a: &[u8],
        b: &[u8],
        epoch: u64,
        valid_until: u64,
    ) -> Certificate {
        self.sign_for(&self.bridge.party(), stage, id, evidence, a, b, epoch, valid_until)
    }

    /// For the bridge named `party`, by the same validators.
    #[allow(clippy::too_many_arguments)]
    fn sign_for(
        &self,
        party: &BytesN<32>,
        stage: Stage,
        id: &BytesN<32>,
        evidence: &BytesN<32>,
        a: &[u8],
        b: &[u8],
        epoch: u64,
        valid_until: u64,
    ) -> Certificate {
        let env = &self.env;
        let digest = attestation_digest(env, LOCAL, party, stage, id, evidence, epoch, valid_until).to_array();
        let signatures = |name: char, members: &[u8]| {
            let mut keys: List<_> = members.iter().map(|n| key(name, *n)).collect();
            keys.sort_by_key(|k| address_of(env, k).to_array());
            Vec::from_iter(
                env,
                keys.iter().map(|k| {
                    let (signature, recovery) = k.sign_prehash_recoverable(&digest).unwrap();
                    let mut bytes = [0; 65];
                    bytes[..64].copy_from_slice(&signature.to_bytes());
                    bytes[64] = 27 + recovery.to_byte();
                    BytesN::from_array(env, &bytes)
                }),
            )
        };
        Certificate { epoch, valid_until, signatures_a: signatures('a', a), signatures_b: signatures('b', b) }
    }

    fn lock(&self, amount: u128) -> BytesN<32> {
        let refund_after = self.now() + HOUR;
        self.bridge.lock(
            &self.alice,
            &self.evm(0xaa),
            &amount,
            &0,
            &self.hashlock(),
            &refund_after,
            &(refund_after + HOUR),
        )
    }

    fn processing(&self, amount: u128) -> BytesN<32> {
        let id = self.lock(amount);
        let evidence = receipt_hash(&self.env, &self.receipt(7));
        self.bridge.mark_processing(
            &id,
            &self.receipt(7),
            &self.sign(Stage::RegistryFinalized, &id, &evidence, &[1, 2], &[]),
        );
        id
    }

    /// A transfer locked on the EVM side for `recipient`.
    fn incoming(&self, recipient: &Address, number: u64) -> Transfer {
        Transfer {
            source_chain_id: REMOTE,
            source_bridge: self.evm(0xb1),
            source_token: self.evm(0x70),
            destination_chain_id: LOCAL,
            destination_bridge: self.bridge.party(),
            destination_token: party(&self.asset.token),
            nonce: nonce(&self.env, number),
            depositor: self.evm(0xaa),
            recipient: party(recipient),
            amount: 100 * XFN,
            minimum_recipient_amount: 98 * XFN,
            hashlock: self.hashlock(),
            refund_after: self.now() + HOUR,
            burn_before: self.now() + 2 * HOUR,
        }
    }

    fn register(&self, transfer: &Transfer) -> Result<BytesN<32>, Error> {
        let id = transfer_id(&self.env, transfer);
        let receipt = self.receipt(1);
        let certificate = self.sign(Stage::LockFinalized, &id, &receipt_hash(&self.env, &receipt), &[1, 3], &[]);
        flat(self.bridge.try_register(transfer, &receipt, &certificate))
    }

    fn burn_evidence(&self, n: u8) -> BurnEvidence {
        BurnEvidence { receipt: self.receipt(n), supply_after_burn: 5 }
    }

    fn mint(&self, transfer: &Transfer, burn: u8, a: &[u8], b: &[u8]) -> Result<(), Error> {
        let id = transfer_id(&self.env, transfer);
        let evidence = self.burn_evidence(burn);
        let certificate = self.sign(Stage::BurnFinalized, &id, &evidence_hash(&self.env, &evidence), a, b);
        flat(self.bridge.try_mint(transfer, &evidence, &certificate))
    }

    /// A new bridge that knows `self.bridge` as the one it replaces. Not paired and not appointed.
    fn successor(&self) -> BridgeClient<'static> {
        let replaced = Predecessor { bridge: self.bridge.party(), counterpart: self.evm(0xb1) };
        let arguments = (&self.admin, &self.controller.address, LOCAL, REMOTE, validators(&self.env), Some(replaced));
        BridgeClient::new(&self.env, &self.env.register(Bridge, arguments))
    }

    /// Replaces `self.bridge` two days from now: the new bridge is paired with a new one on the other chain and
    /// appointed.
    fn replace(&self) -> BridgeClient<'static> {
        self.env.mock_all_auths();
        let next = self.successor();
        next.set_counterpart(&self.evm(0xb2), &self.evm(0x70));
        self.controller.propose(&ControllerProposal::BridgeMinter(next.address.clone()));
        self.wait(2 * DAY);
        self.controller.activate(&ControllerSlot::BridgeMinter);
        self.env.set_auths(&[]);
        next
    }

    /// Both groups of `bridge` attest burn `burn` of `transfer`, as it is.
    fn attested(&self, bridge: &BridgeClient, transfer: &Transfer, burn: u8) -> (BurnEvidence, Certificate) {
        let (id, evidence) = (transfer_id(&self.env, transfer), self.burn_evidence(burn));
        let (hash, both, until) = (evidence_hash(&self.env, &evidence), [1, 2], self.now() + HOUR);
        let certificate = self.sign_for(
            &bridge.party(),
            Stage::BurnFinalized,
            &id,
            &hash,
            &both,
            &both,
            bridge.config().epoch,
            until,
        );
        (evidence, certificate)
    }

    fn inherit(&self, bridge: &BridgeClient, transfer: &Transfer, burn: u8) -> Result<(), Error> {
        let (evidence, certificate) = self.attested(bridge, transfer, burn);
        flat(bridge.try_mint_inherited(transfer, &evidence, &certificate))
    }

    /// Why the controller refuses an inherited mint that the bridge lets through. Its error arrives as it is.
    fn refused(&self, bridge: &BridgeClient, transfer: &Transfer, burn: u8) -> ControllerError {
        let (evidence, certificate) = self.attested(bridge, transfer, burn);
        match bridge.try_mint_inherited(transfer, &evidence, &certificate) {
            Err(Ok(error)) => ControllerError::try_from(error).unwrap(),
            other => panic!("{other:?}"),
        }
    }
}

type Tried<T, C> = Result<Result<T, C>, Result<soroban_sdk::Error, soroban_sdk::InvokeError>>;

fn flat<T, C>(result: Tried<T, C>) -> Result<T, Error> {
    match result {
        Ok(value) => Ok(value.unwrap_or_else(|_| panic!("bad return value"))),
        Err(Ok(error)) => Err(Error::try_from(error).unwrap_or_else(|_| panic!("foreign error {error:?}"))),
        Err(Err(error)) => panic!("{error:?}"),
    }
}

#[test]
fn sends_to_the_other_chain() {
    let w = World::new();
    let id = w.processing(100 * XFN);
    assert_eq!((w.balance(&w.alice), w.balance(&w.bridge.address)), (900 * XFN, 100 * XFN));
    let evidence = receipt_hash(&w.env, &w.receipt(7));
    let certificate = w.sign(Stage::AuthorizeBurn, &id, &evidence, &[], &[1, 2]);
    // Nobody has to authorize anything here: the certificate and the secret are what counts.
    w.env.set_auths(&[]);
    w.bridge.burn(&id, &w.secret(), &certificate);
    assert_eq!((w.balance(&w.bridge.address), w.balance(&w.controller.address)), (0, 0));
    assert_eq!(w.controller.supply(), GENESIS - 100 * XFN);
    let config = w.bridge.config();
    assert_eq!((config.total_locked, config.total_burned), (0, 100 * XFN));
    assert_eq!(w.bridge.deposit(&id).unwrap().status, DepositStatus::Burned);
    // Final: neither a second burn nor a refund.
    assert_eq!(flat(w.bridge.try_burn(&id, &w.secret(), &certificate)), Err(Error::InvalidState));
    w.wait(10 * DAY);
    assert_eq!(flat(w.bridge.try_refund(&id)), Err(Error::InvalidState));
}

#[test]
fn burning_needs_group_b_the_secret_and_time() {
    let w = World::new();
    let id = w.processing(XFN);
    let evidence = receipt_hash(&w.env, &w.receipt(7));
    let good = w.sign(Stage::AuthorizeBurn, &id, &evidence, &[], &[1, 2]);
    let wrong = |secret: &BytesN<32>, c: &Certificate| flat(w.bridge.try_burn(&id, secret, c)).unwrap_err();
    assert_eq!(wrong(&w.evm(1), &good), Error::InvalidPreimage);
    // Group A's signatures in group B's place.
    let mut swapped = w.sign(Stage::AuthorizeBurn, &id, &evidence, &[1, 2], &[]);
    swapped.signatures_b = swapped.signatures_a.clone();
    assert_eq!(wrong(&w.secret(), &swapped), Error::InvalidSignature);
    // Another registry receipt than the one the deposit is bound to.
    let other = w.sign(Stage::AuthorizeBurn, &id, &receipt_hash(&w.env, &w.receipt(8)), &[], &[1, 2]);
    assert_eq!(wrong(&w.secret(), &other), Error::InvalidSignature);
    w.wait(2 * HOUR);
    let late = w.sign(Stage::AuthorizeBurn, &id, &evidence, &[], &[1, 2]);
    assert_eq!(wrong(&w.secret(), &late), Error::InvalidDeadline);
    let locked = w.lock(XFN);
    let early = w.sign(Stage::AuthorizeBurn, &locked, &evidence, &[], &[1, 2]);
    assert_eq!(flat(w.bridge.try_burn(&locked, &w.secret(), &early)), Err(Error::InvalidState));
}

#[test]
fn refunds_in_full_after_the_deadline() {
    let w = World::new();
    let locked = w.lock(100 * XFN);
    let processing = w.processing(50 * XFN);
    assert_eq!(flat(w.bridge.try_refund(&locked)), Err(Error::InvalidDeadline));
    w.wait(HOUR);
    w.bridge.refund(&locked);
    assert_eq!(flat(w.bridge.try_refund(&processing)), Err(Error::InvalidDeadline));
    w.wait(HOUR);
    w.bridge.refund(&processing);
    assert_eq!(w.balance(&w.alice), 1_000 * XFN);
    assert_eq!(flat(w.bridge.try_refund(&locked)), Err(Error::InvalidState));
    assert_eq!(flat(w.bridge.try_refund(&w.evm(1))), Err(Error::InvalidState));
    let config = w.bridge.config();
    assert_eq!((config.total_locked, config.total_refunded), (0, 150 * XFN));
}

#[test]
fn lock_refuses_what_could_not_arrive() {
    let w = World::new();
    let (now, hash) = (w.now(), w.hashlock());
    let lock = |to: &BytesN<32>, amount: u128, minimum: u128, hash: &BytesN<32>, refund: u64, burn: u64| {
        flat(w.bridge.try_lock(&w.alice, to, &amount, &minimum, hash, &refund, &burn)).unwrap_err()
    };
    let (bob, later) = (w.evm(0xaa), now + HOUR);
    assert_eq!(lock(&bob, 0, 0, &hash, later, later + 1), Error::InvalidAmount);
    assert_eq!(lock(&bob, MAX_SUPPLY + 1, 0, &hash, later, later + 1), Error::InvalidAmount);
    assert_eq!(lock(&bob, 5, 6, &hash, later, later + 1), Error::InvalidAmount);
    let not_evm = BytesN::from_array(&w.env, &[1; 32]);
    for to in [not_evm, w.evm(0), w.evm(0xb1), w.evm(0x70)] {
        assert_eq!(lock(&to, XFN, 0, &hash, later, later + 1), Error::InvalidParty);
    }
    assert_eq!(lock(&bob, XFN, 0, &w.evm(0), later, later + 1), Error::InvalidPreimage);
    assert_eq!(lock(&bob, XFN, 0, &hash, now, later), Error::InvalidDeadline);
    assert_eq!(lock(&bob, XFN, 0, &hash, later, later), Error::InvalidDeadline);
    w.env.set_auths(&[]);
    assert!(w.bridge.try_lock(&w.alice, &bob, &XFN, &0, &hash, &later, &(later + 1)).is_err());
}

#[test]
fn receives_from_the_other_chain() {
    let w = World::new();
    let bob = w.asset.holder(&w.env, 3);
    let treasury = w.asset.holder(&w.env, 4);
    w.raise_fee(200, &treasury);
    w.env.set_auths(&[]);
    let transfer = w.incoming(&bob, 0);
    assert_eq!(w.mint(&transfer, 9, &[1, 2], &[1, 2]), Err(Error::InvalidState));
    let id = w.register(&transfer).unwrap();
    assert_eq!((w.balance(&bob), w.controller.supply()), (0, GENESIS), "registering mints nothing");
    assert_eq!(w.register(&transfer), Err(Error::InvalidState));
    w.mint(&transfer, 9, &[1, 2], &[2, 3]).unwrap();
    assert_eq!((w.balance(&bob), w.balance(&treasury)), (98 * XFN, 2 * XFN));
    assert_eq!(w.controller.supply(), GENESIS + 100 * XFN);
    assert_eq!(w.bridge.registry(&id), Some(RegistryStatus::Minted));
    assert_eq!(w.mint(&transfer, 9, &[1, 2], &[2, 3]), Err(Error::InvalidState));
    assert_eq!(w.register(&transfer), Err(Error::InvalidState));
    // Another transfer cannot use the same burn.
    let second = w.incoming(&bob, 1);
    w.register(&second).unwrap();
    let evidence = w.burn_evidence(9);
    let id = transfer_id(&w.env, &second);
    let certificate = w.sign(Stage::BurnFinalized, &id, &evidence_hash(&w.env, &evidence), &[1, 2], &[1, 2]);
    assert!(w.bridge.try_mint(&second, &evidence, &certificate).is_err());
    w.mint(&second, 10, &[1, 2], &[1, 2]).unwrap();
}

#[test]
fn minting_needs_a_quorum_of_both_groups() {
    let w = World::new();
    let transfer = w.incoming(&w.asset.holder(&w.env, 3), 0);
    let id = w.register(&transfer).unwrap();
    for (a, b) in [(&[1, 2][..], &[1][..]), (&[1], &[1, 2]), (&[1, 2, 3], &[1, 2]), (&[], &[1, 2]), (&[1, 2], &[])] {
        assert_eq!(w.mint(&transfer, 9, a, b), Err(Error::InvalidCertificate));
    }
    // The same validator twice, an outsider, and signatures out of order.
    assert_eq!(w.mint(&transfer, 9, &[1, 1], &[1, 2]), Err(Error::InvalidSignature));
    assert_eq!(w.mint(&transfer, 9, &[1, 9], &[1, 2]), Err(Error::InvalidSignature));
    let evidence = w.burn_evidence(9);
    let hash = evidence_hash(&w.env, &evidence);
    let mint = |c: &Certificate| flat(w.bridge.try_mint(&transfer, &evidence, c)).unwrap_err();
    let mut c = w.sign(Stage::BurnFinalized, &id, &hash, &[1, 2], &[1, 2]);
    c.signatures_a = Vec::from_iter(&w.env, c.signatures_a.iter().rev());
    assert_eq!(mint(&c), Error::InvalidSignature);
    // Attestations of an earlier step, an old set of validators, and an expired certificate.
    assert_eq!(mint(&w.sign(Stage::LockFinalized, &id, &hash, &[1, 2], &[1, 2])), Error::InvalidSignature);
    let (now, both) = (w.now(), [1, 2]);
    assert_eq!(mint(&w.sign_as(Stage::BurnFinalized, &id, &hash, &both, &both, 2, now)), Error::InvalidCertificate);
    assert_eq!(mint(&w.sign_as(Stage::BurnFinalized, &id, &hash, &both, &both, 1, now - 1)), Error::InvalidCertificate);
    // A recovery byte other than 27 or 28.
    let mut c = w.sign(Stage::BurnFinalized, &id, &hash, &both, &both);
    let mut first = c.signatures_a.get_unchecked(0).to_array();
    first[64] -= 27;
    c.signatures_a.set(0, BytesN::from_array(&w.env, &first));
    assert_eq!(mint(&c), Error::InvalidSignature);
    assert_eq!(w.controller.supply(), GENESIS);
}

#[test]
fn a_recipient_who_cannot_receive_is_refused_before_the_source_burn() {
    let w = World::new();
    let bob = account(&w.env, 3);
    let transfer = w.incoming(&bob, 0);
    assert_eq!(w.register(&transfer), Err(Error::RecipientCannotReceive));
    // A limit that is too low delays the mint but does not lose it.
    w.asset.trust(&w.env, &bob, stellar_amount(transfer.amount) as i64 - 1);
    let id = w.register(&transfer).unwrap();
    let evidence = w.burn_evidence(9);
    let certificate = w.sign(Stage::BurnFinalized, &id, &evidence_hash(&w.env, &evidence), &[1, 2], &[1, 2]);
    assert!(w.bridge.try_mint(&transfer, &evidence, &certificate).is_err());
    assert_eq!(w.bridge.registry(&id), Some(RegistryStatus::AwaitingBurn));
    w.asset.trust(&w.env, &bob, stellar_amount(transfer.amount) as i64);
    w.bridge.mint(&transfer, &evidence, &certificate);
    assert_eq!(w.balance(&bob), transfer.amount);
    // A contract as recipient names an account that does not exist.
    assert_eq!(w.register(&w.incoming(&w.controller.address, 1)), Err(Error::RecipientCannotReceive));
    // The issuer would destroy what it is sent.
    assert_eq!(w.register(&w.incoming(&w.asset.issuer, 1)), Err(Error::RecipientCannotReceive));
    // More than the supply cap leaves room for, once the limit for one mint is out of the way.
    w.controller.propose(&ControllerProposal::MaxBridgeMint(MAX_SUPPLY));
    w.wait(2 * DAY);
    w.controller.activate(&ControllerSlot::MaxBridgeMint);
    let mut large = w.incoming(&bob, 2);
    large.amount = MAX_SUPPLY - w.controller.supply() + 1;
    assert_eq!(w.register(&large), Err(Error::RecipientCannotReceive));
}

#[test]
fn registration_refuses_what_the_controller_would_not_mint_now() {
    let w = World::new();
    let (bob, treasury) = (w.asset.holder(&w.env, 3), account(&w.env, 4));
    w.raise_fee(100, &treasury);
    let transfer = w.incoming(&bob, 0);
    // While the fee has nowhere to go.
    assert_eq!(w.register(&transfer), Err(Error::MintingClosed));
    // While mints are paused.
    w.controller.pause(&w.admin);
    assert_eq!(w.register(&transfer), Err(Error::MintingClosed));
    w.controller.unpause();
    w.asset.trust(&w.env, &treasury, i64::MAX);
    // More than one mint may carry.
    let mut large = w.incoming(&bob, 1);
    large.amount = DEFAULT_MAX_BRIDGE_MINT + 1;
    assert_eq!(w.register(&large), Err(Error::InvalidAmount));
    // Nothing was registered by the refusals, and the same transfer is accepted once the cause is gone.
    let id = w.register(&transfer).unwrap();
    assert_eq!(w.bridge.registry(&id), Some(RegistryStatus::AwaitingBurn));
    assert_eq!(w.mint(&transfer, 9, &[1, 2], &[1, 2]), Ok(()));
    assert_eq!((w.balance(&bob), w.balance(&treasury)), (99 * XFN, XFN));
    // Once this bridge is no longer the appointed one.
    w.controller.clear_bridge_minter();
    assert_eq!(w.register(&w.incoming(&bob, 2)), Err(Error::MintingClosed));
}

#[test]
fn incoming_transfers_must_be_for_this_pair() {
    let w = World::new();
    let bob = w.asset.holder(&w.env, 3);
    let good = w.incoming(&bob, 0);
    let x = w.evm(0xcc);
    let changes: [&dyn Fn(&mut Transfer); 16] = [
        &|t| t.source_chain_id = 2,
        &|t| t.source_bridge = x.clone(),
        &|t| t.source_token = x.clone(),
        &|t| t.destination_chain_id = 2,
        &|t| t.destination_bridge = x.clone(),
        &|t| t.destination_token = x.clone(),
        &|t| t.depositor = t.recipient.clone(),
        &|t| t.recipient = w.evm(0),
        &|t| t.recipient = t.destination_bridge.clone(),
        &|t| t.recipient = t.destination_token.clone(),
        &|t| t.amount = 0,
        &|t| t.amount = MAX_SUPPLY + 1,
        &|t| t.minimum_recipient_amount = t.amount + 1,
        &|t| t.hashlock = w.evm(0),
        &|t| t.refund_after = 0,
        &|t| t.burn_before = t.refund_after,
    ];
    for (i, change) in changes.iter().enumerate() {
        let mut transfer = good.clone();
        change(&mut transfer);
        assert_eq!(w.register(&transfer), Err(Error::InvalidTransfer), "change {i}");
    }
    w.wait(HOUR);
    assert_eq!(w.register(&good), Err(Error::InvalidDeadline));
}

#[test]
fn a_registration_is_cancelled_only_after_the_source_can_no_longer_burn() {
    let w = World::new();
    let transfer = w.incoming(&w.asset.holder(&w.env, 3), 0);
    let id = w.register(&transfer).unwrap();
    let receipt = w.receipt(5);
    let evidence = receipt_hash(&w.env, &receipt);
    let cancel = |a: &[u8], b: &[u8]| {
        let certificate = w.sign(Stage::RefundFinalized, &id, &evidence, a, b);
        flat(w.bridge.try_cancel_registration(&transfer, &receipt, &certificate))
    };
    assert_eq!(cancel(&[1, 2], &[1, 2]), Err(Error::InvalidDeadline));
    w.wait(2 * HOUR);
    assert_eq!(cancel(&[1, 2], &[]), Err(Error::InvalidCertificate));
    cancel(&[1, 2], &[1, 2]).unwrap();
    assert_eq!(w.bridge.registry(&id), Some(RegistryStatus::Cancelled));
    assert_eq!(w.mint(&transfer, 9, &[1, 2], &[1, 2]), Err(Error::InvalidState));
}

#[test]
fn rotation_waits_and_ends_old_certificates() {
    let w = World::new();
    let transfer = w.incoming(&w.asset.holder(&w.env, 3), 0);
    let id = w.register(&transfer).unwrap();
    let evidence = w.burn_evidence(9);
    let old = w.sign_as(
        Stage::BurnFinalized,
        &id,
        &evidence_hash(&w.env, &evidence),
        &[1, 2],
        &[1, 2],
        1,
        w.now() + 30 * DAY,
    );
    let mut next = validators(&w.env);
    next.quorum_a = 1;
    w.bridge.propose(&Proposal::Validators(next));
    w.wait(2 * DAY - 1);
    assert_eq!(flat(w.bridge.try_activate(&Slot::Validators)), Err(Error::ProposalNotReady));
    w.wait(1);
    w.bridge.activate(&Slot::Validators);
    assert_eq!(flat(w.bridge.try_mint(&transfer, &evidence, &old)), Err(Error::InvalidCertificate));
    w.mint(&transfer, 9, &[3], &[1, 2]).unwrap();
}

#[test]
fn governance_is_restricted() {
    let w = World::new();
    let env = &w.env;
    let refused = |change: &dyn Fn(&mut Validators)| {
        let mut v = validators(env);
        change(&mut v);
        flat(w.bridge.try_propose(&Proposal::Validators(v)))
    };
    let (a1, zero) = (group(env, 'a').get_unchecked(0), BytesN::from_array(env, &[0; 20]));
    let bad: [&dyn Fn(&mut Validators); 7] = [
        &|v| v.quorum_a = 0,
        &|v| v.quorum_b = 4,
        &|v| v.group_a = Vec::new(env),
        &|v| v.group_b.push_back(a1.clone()),
        &|v| v.group_a.push_back(a1.clone()),
        &|v| v.group_a.push_back(zero.clone()),
        &|v| (0..17).for_each(|n| v.group_a.push_back(BytesN::from_array(env, &[0x80 + n; 20]))),
    ];
    for change in bad {
        assert_eq!(refused(change), Err(Error::InvalidConfiguration));
    }
    assert_eq!(
        flat(w.bridge.try_set_counterpart(&w.evm(1), &w.evm(2))),
        Err(Error::InvalidConfiguration),
        "pairing happens once"
    );
    // A handover voids the rotation the old administrator had announced.
    let next = account(env, 5);
    w.bridge.propose(&Proposal::Validators(validators(env)));
    w.bridge.propose(&Proposal::Admin(next.clone()));
    w.wait(2 * DAY);
    w.bridge.activate(&Slot::Admin);
    assert_eq!(flat(w.bridge.try_activate(&Slot::Validators)), Err(Error::NoSuchProposal));
    assert_eq!((w.bridge.config().admin, w.bridge.config().guardian), (next.clone(), next.clone()));
    let guardian = account(env, 6);
    w.bridge.set_guardian(&guardian);
    w.bridge.propose(&Proposal::Validators(validators(env)));
    assert_eq!(flat(w.bridge.try_cancel(&w.admin, &Slot::Validators)), Err(Error::NotAuthorizedRole));
    w.bridge.cancel(&guardian, &Slot::Validators);
    // A handover is the administrator's alone to withdraw.
    w.bridge.propose(&Proposal::Admin(account(env, 7)));
    assert_eq!(flat(w.bridge.try_cancel(&guardian, &Slot::Admin)), Err(Error::NotAuthorizedRole));
    w.bridge.cancel(&next, &Slot::Admin);

    env.set_auths(&[]);
    let calls: List<bool> = std::vec![
        w.bridge.try_propose(&Proposal::Admin(guardian.clone())).is_err(),
        w.bridge.try_set_guardian(&guardian).is_err(),
        w.bridge.try_set_counterpart(&w.evm(1), &w.evm(2)).is_err(),
        w.bridge.try_recover_excess(&guardian).is_err(),
        w.bridge.try_cancel(&next, &Slot::Admin).is_err(),
    ];
    assert!(calls.iter().all(|refused| *refused), "{calls:?}");
}

#[test]
fn recovers_only_what_is_not_escrow() {
    let w = World::new();
    w.lock(100 * XFN);
    assert_eq!(flat(w.bridge.try_recover_excess(&w.admin)), Err(Error::InvalidAmount));
    token::TokenClient::new(&w.env, &w.asset.token).transfer(&w.alice, &w.bridge.address, &7);
    w.bridge.recover_excess(&w.alice);
    assert_eq!(w.balance(&w.bridge.address), 100 * XFN);
    assert_eq!(w.balance(&w.alice), 900 * XFN);
}

// ---------------------------------------------------------------- replacing the bridge
// The controller lets one bridge mint, so the old one cannot finish a transfer that is under way. The new bridge,
// made to know the one it replaces, does.

#[test]
fn the_old_bridge_cannot_mint_once_replaced() {
    let w = World::new();
    let bob = w.asset.holder(&w.env, 3);
    let transfer = w.incoming(&bob, 0);
    let id = w.register(&transfer).unwrap();
    w.replace();
    let (evidence, certificate) = w.attested(&w.bridge, &transfer, 9);
    assert!(w.bridge.try_mint(&transfer, &evidence, &certificate).is_err());
    assert_eq!(w.bridge.registry(&id), Some(RegistryStatus::AwaitingBurn));
    assert_eq!((w.balance(&bob), w.controller.supply()), (0, GENESIS));
}

#[test]
fn the_new_bridge_mints_what_was_burned_for_the_old_one() {
    let w = World::new();
    let (bob, treasury) = (w.asset.holder(&w.env, 3), w.asset.holder(&w.env, 4));
    w.raise_fee(200, &treasury);
    let transfer = w.incoming(&bob, 0);
    let id = w.register(&transfer).unwrap();
    let next = w.replace();
    assert_eq!(next.predecessor(), Some(Predecessor { bridge: w.bridge.party(), counterpart: w.evm(0xb1) }));
    // Nobody has to authorize anything, and the old bridge's registration plays no part.
    w.inherit(&next, &transfer, 9).unwrap();
    assert_eq!((w.balance(&bob), w.balance(&treasury)), (98 * XFN, 2 * XFN));
    assert_eq!(w.controller.supply(), GENESIS + 100 * XFN);
    assert_eq!(w.controller.mint_record(&id).unwrap().recipient, bob);
    let config = next.config();
    assert_eq!((config.total_inherited, config.total_minted), (100 * XFN, 0));
    assert_eq!((next.registry(&id), w.bridge.registry(&id)), (None, Some(RegistryStatus::AwaitingBurn)));
}

#[test]
fn an_inherited_transfer_is_minted_once() {
    let w = World::new();
    let bob = w.asset.holder(&w.env, 3);
    let (transfer, other) = (w.incoming(&bob, 0), w.incoming(&bob, 1));
    let next = w.replace();
    w.inherit(&next, &transfer, 9).unwrap();
    // Neither again, nor with another burn, nor another transfer with the same burn.
    assert_eq!(w.refused(&next, &transfer, 9), ControllerError::TransferAlreadyMinted);
    assert_eq!(w.refused(&next, &transfer, 10), ControllerError::TransferAlreadyMinted);
    assert_eq!(w.refused(&next, &other, 9), ControllerError::SourceBurnAlreadyMinted);
    assert_eq!((w.balance(&bob), next.config().total_inherited), (100 * XFN, 100 * XFN));
    w.inherit(&next, &other, 10).unwrap();
    assert_eq!(w.controller.supply(), GENESIS + 200 * XFN);
}

#[test]
fn what_the_old_bridge_minted_is_not_inherited() {
    let w = World::new();
    let bob = w.asset.holder(&w.env, 3);
    let transfer = w.incoming(&bob, 0);
    w.register(&transfer).unwrap();
    w.mint(&transfer, 9, &[1, 2], &[1, 2]).unwrap();
    let next = w.replace();
    assert_eq!(w.refused(&next, &transfer, 9), ControllerError::TransferAlreadyMinted);
    assert_eq!(w.refused(&next, &transfer, 10), ControllerError::TransferAlreadyMinted);
    assert_eq!((w.balance(&bob), w.controller.supply()), (100 * XFN, GENESIS + 100 * XFN));
}

#[test]
fn inherits_only_transfers_for_the_bridge_it_replaced() {
    let w = World::new();
    let bob = w.asset.holder(&w.env, 3);
    let good = w.incoming(&bob, 0);
    let next = w.replace();
    let (old, new, there, x) = (w.bridge.party(), next.party(), w.evm(0xb2), w.evm(0xcc));
    // Each of these is attested by both groups; only the transfer itself stands in the way.
    let changes: [&dyn Fn(&mut Transfer); 19] = [
        // Its own transfers, those of the new pair, and those for another bridge.
        &|t| (t.source_bridge, t.destination_bridge) = (there.clone(), new.clone()),
        &|t| t.source_bridge = there.clone(),
        &|t| t.destination_bridge = new.clone(),
        &|t| t.source_bridge = x.clone(),
        &|t| t.destination_bridge = x.clone(),
        &|t| (t.source_bridge, t.destination_bridge) = (old.clone(), w.evm(0xb1)),
        &|t| t.source_chain_id = 2,
        &|t| t.source_token = x.clone(),
        &|t| t.destination_chain_id = 2,
        &|t| t.destination_token = x.clone(),
        &|t| t.depositor = t.recipient.clone(),
        &|t| t.recipient = w.evm(0),
        &|t| t.recipient = new.clone(),
        &|t| t.recipient = t.destination_token.clone(),
        &|t| t.amount = 0,
        &|t| t.amount = MAX_SUPPLY + 1,
        &|t| t.minimum_recipient_amount = t.amount + 1,
        &|t| t.hashlock = w.evm(0),
        &|t| t.burn_before = t.refund_after,
    ];
    for (i, change) in changes.iter().enumerate() {
        let mut transfer = good.clone();
        change(&mut transfer);
        assert_eq!(w.inherit(&next, &transfer, 9), Err(Error::InvalidTransfer), "change {i}");
    }
    let (mut evidence, certificate) = w.attested(&next, &good, 9);
    evidence.receipt.block_number = 0;
    assert_eq!(flat(next.try_mint_inherited(&good, &evidence, &certificate)), Err(Error::InvalidReceipt));
    assert_eq!(w.controller.supply(), GENESIS);
    // The transfer itself is fine, also long after its deadlines.
    w.wait(10 * DAY);
    w.inherit(&next, &good, 9).unwrap();
    // And the new bridge's own transfers go the ordinary way only.
    let mut own = good.clone();
    (own.source_bridge, own.destination_bridge) = (there.clone(), new.clone());
    assert_eq!(w.inherit(&next, &own, 10), Err(Error::InvalidTransfer));
}

#[test]
fn a_bridge_that_replaces_none_inherits_nothing() {
    let w = World::new();
    let transfer = w.incoming(&w.asset.holder(&w.env, 3), 0);
    assert_eq!(w.bridge.predecessor(), None);
    assert_eq!(w.inherit(&w.bridge, &transfer, 9), Err(Error::InvalidTransfer));
    assert_eq!(w.controller.supply(), GENESIS);
}

#[test]
fn an_unpaired_bridge_inherits_nothing() {
    let w = World::new();
    let transfer = w.incoming(&w.asset.holder(&w.env, 3), 0);
    let unpaired = w.successor();
    assert_eq!(w.inherit(&unpaired, &transfer, 9), Err(Error::NotPaired));
}

#[test]
fn inheriting_needs_both_groups_of_the_new_bridge() {
    let w = World::new();
    let transfer = w.incoming(&w.asset.holder(&w.env, 3), 0);
    let next = w.replace();
    let (id, evidence) = (transfer_id(&w.env, &transfer), w.burn_evidence(9));
    let (hash, here, until) = (evidence_hash(&w.env, &evidence), next.party(), w.now() + HOUR);
    let inherit = |c: &Certificate| flat(next.try_mint_inherited(&transfer, &evidence, c)).unwrap_err();
    let sign = |party: &BytesN<32>, stage: Stage, hash: &BytesN<32>, a: &[u8], b: &[u8]| {
        w.sign_for(party, stage, &id, hash, a, b, 1, until)
    };
    for (a, b) in [(&[1, 2][..], &[][..]), (&[], &[1, 2]), (&[1, 2], &[1]), (&[1], &[1, 2])] {
        assert_eq!(inherit(&sign(&here, Stage::BurnFinalized, &hash, a, b)), Error::InvalidCertificate);
    }
    assert_eq!(inherit(&sign(&here, Stage::BurnFinalized, &hash, &[1, 9], &[1, 2])), Error::InvalidSignature);
    // What the validators signed for the old bridge is for the old bridge.
    let old = w.bridge.party();
    assert_eq!(inherit(&sign(&old, Stage::BurnFinalized, &hash, &[1, 2], &[1, 2])), Error::InvalidSignature);
    // Nor does another step do, or other evidence, or another transfer's certificate.
    assert_eq!(inherit(&sign(&here, Stage::RefundFinalized, &hash, &[1, 2], &[1, 2])), Error::InvalidSignature);
    assert_eq!(inherit(&sign(&here, Stage::LockFinalized, &hash, &[1, 2], &[1, 2])), Error::InvalidSignature);
    let other = evidence_hash(&w.env, &w.burn_evidence(10));
    assert_eq!(inherit(&sign(&here, Stage::BurnFinalized, &other, &[1, 2], &[1, 2])), Error::InvalidSignature);
    let (_, another) = w.attested(&next, &w.incoming(&w.asset.holder(&w.env, 4), 1), 9);
    assert_eq!(inherit(&another), Error::InvalidSignature);
    // An old set of validators and an expired certificate.
    let both = [1, 2];
    let stale = w.sign_for(&here, Stage::BurnFinalized, &id, &hash, &both, &both, 2, until);
    assert_eq!(inherit(&stale), Error::InvalidCertificate);
    let expired = w.sign_for(&here, Stage::BurnFinalized, &id, &hash, &both, &both, 1, w.now() - 1);
    assert_eq!(inherit(&expired), Error::InvalidCertificate);
    assert_eq!((w.controller.supply(), next.config().total_inherited), (GENESIS, 0));
    inherit_ok(&w, &next, &transfer);
}

fn inherit_ok(w: &World, bridge: &BridgeClient, transfer: &Transfer) {
    w.inherit(bridge, transfer, 9).unwrap();
    assert_eq!(bridge.config().total_inherited, transfer.amount);
}

#[test]
fn the_pause_and_the_limit_hold_for_inherited_transfers() {
    let w = World::new();
    let bob = w.asset.holder(&w.env, 3);
    let transfer = w.incoming(&bob, 0);
    let next = w.replace();
    let governed = |change: &dyn Fn()| {
        w.env.mock_all_auths();
        change();
        w.env.set_auths(&[]);
    };
    governed(&|| w.controller.pause(&w.admin));
    assert_eq!(w.refused(&next, &transfer, 9), ControllerError::BridgePaused);
    governed(&|| w.controller.unpause());
    governed(&|| w.controller.lower_max_bridge_mint(&(99 * XFN)));
    assert_eq!(w.refused(&next, &transfer, 9), ControllerError::AmountAboveLimit);
    assert_eq!((w.balance(&bob), next.config().total_inherited), (0, 0));

    let mut small = w.incoming(&bob, 1);
    small.amount = 99 * XFN;
    w.inherit(&next, &small, 9).unwrap();
    assert_eq!(w.balance(&bob), 99 * XFN);
    // A new bridge that was not appointed mints nothing.
    governed(&|| w.controller.clear_bridge_minter());
    assert_eq!(w.refused(&next, &w.incoming(&bob, 2), 10), ControllerError::NoBridgeMinter);
}

#[test]
fn what_is_locked_in_the_old_bridge_is_refunded() {
    let w = World::new();
    let next = w.successor();
    next.set_counterpart(&w.evm(0xb2), &w.evm(0x70));
    w.controller.propose(&ControllerProposal::BridgeMinter(next.address.clone()));
    w.wait(2 * DAY);
    let (locked, processing) = (w.lock(100 * XFN), w.processing(50 * XFN));
    w.controller.activate(&ControllerSlot::BridgeMinter);
    w.env.set_auths(&[]);

    // It can no longer be burned.
    let evidence = receipt_hash(&w.env, &w.receipt(7));
    let certificate = w.sign(Stage::AuthorizeBurn, &processing, &evidence, &[], &[1, 2]);
    assert!(w.bridge.try_burn(&processing, &w.secret(), &certificate).is_err());
    assert_eq!(w.bridge.deposit(&processing).unwrap().status, DepositStatus::Processing);
    assert_eq!((w.balance(&w.bridge.address), w.controller.supply()), (150 * XFN, GENESIS));

    w.wait(HOUR);
    w.bridge.refund(&locked);
    w.wait(HOUR);
    w.bridge.refund(&processing);
    assert_eq!((w.balance(&w.alice), w.balance(&w.bridge.address)), (1_000 * XFN, 0));
    assert_eq!(w.bridge.config().total_refunded, 150 * XFN);
}

#[test]
fn a_predecessor_is_named_in_full_and_is_another_contract() {
    let w = World::new();
    let env = &w.env;
    let deploy = |at: &Address, bridge: BytesN<32>, counterpart: BytesN<32>| {
        let arguments = (
            &w.admin,
            &w.controller.address,
            LOCAL,
            REMOTE,
            validators(env),
            Some(Predecessor { bridge, counterpart }),
        );
        fails(|| drop(env.register_at(at, Bridge, arguments)))
    };
    let (at, old, there) = (Address::generate(env), w.bridge.party(), w.evm(0xb1));
    assert!(deploy(&at, w.evm(0), there.clone()));
    assert!(deploy(&at, old.clone(), w.evm(0)));
    // Itself, and the token.
    assert!(deploy(&at, party(&at), there.clone()));
    assert!(deploy(&at, party(&w.asset.token), there.clone()));
    assert!(!deploy(&at, old.clone(), there.clone()));
    let bridge = BridgeClient::new(env, &at);
    assert_eq!(bridge.predecessor(), Some(Predecessor { bridge: old, counterpart: there }));
    assert_eq!(bridge.config().total_inherited, 0);
}

fn fails(call: impl FnOnce()) -> bool {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(call)).is_err()
}

#[test]
fn deployment_refuses_chain_ids_that_cannot_be() {
    let w = World::new();
    let deploys = |local: u64, remote: u64| {
        let arguments = (&w.admin, &w.controller.address, local, remote, validators(&w.env), None::<Predecessor>);
        !fails(|| drop(w.env.register(Bridge, arguments)))
    };
    assert!(deploys(LOCAL, REMOTE));
    assert!(!deploys(1, REMOTE), "an EIP-155 ID for Stellar");
    assert!(!deploys(LOCAL, 0), "no other chain");
    assert!(!deploys(LOCAL, LOCAL), "paired with itself");
}

#[test]
fn pairing_needs_a_bridge_and_a_token_of_the_other_chain() {
    let w = World::new();
    let fresh = w.successor();
    let zero = BytesN::from_array(&w.env, &[0; 32]);
    assert_eq!(fresh.counterpart(), None);
    assert_eq!(flat(fresh.try_set_counterpart(&zero, &w.evm(2))), Err(Error::InvalidConfiguration));
    assert_eq!(flat(fresh.try_set_counterpart(&w.evm(1), &zero)), Err(Error::InvalidConfiguration));
    fresh.set_counterpart(&w.evm(1), &w.evm(2));
    assert_eq!(fresh.counterpart(), Some(Counterpart { bridge: w.evm(1), token: w.evm(2), chain_type: EVM }));
}

#[test]
fn a_transfer_is_not_taken_up_after_its_refund_deadline() {
    let w = World::new();
    let id = w.lock(100 * XFN);
    let evidence = receipt_hash(&w.env, &w.receipt(7));
    w.wait(HOUR);
    let certificate = w.sign(Stage::RegistryFinalized, &id, &evidence, &[1, 2], &[]);
    assert_eq!(flat(w.bridge.try_mark_processing(&id, &w.receipt(7), &certificate)), Err(Error::InvalidDeadline));
    w.bridge.refund(&id);
    assert_eq!(w.balance(&w.alice), 1_000 * XFN);
}

#[test]
fn only_a_registration_that_awaits_its_burn_is_cancelled() {
    let w = World::new();
    let transfer = w.incoming(&w.asset.holder(&w.env, 3), 0);
    let id = transfer_id(&w.env, &transfer);
    let receipt = w.receipt(5);
    w.wait(2 * HOUR);
    let certificate = w.sign(Stage::RefundFinalized, &id, &receipt_hash(&w.env, &receipt), &[1, 2], &[1, 2]);
    // Never registered.
    assert_eq!(flat(w.bridge.try_cancel_registration(&transfer, &receipt, &certificate)), Err(Error::InvalidState));
}

#[test]
fn receipts_name_a_transaction_and_a_block() {
    let w = World::new();
    let transfer = w.incoming(&w.asset.holder(&w.env, 3), 0);
    let id = transfer_id(&w.env, &transfer);
    let zero = BytesN::from_array(&w.env, &[0; 32]);
    let refused = |change: &dyn Fn(&mut Receipt)| {
        let mut receipt = w.receipt(1);
        change(&mut receipt);
        let certificate = w.sign(Stage::LockFinalized, &id, &receipt_hash(&w.env, &receipt), &[1, 3], &[]);
        flat(w.bridge.try_register(&transfer, &receipt, &certificate))
    };
    assert_eq!(refused(&|r| r.transaction_reference = zero.clone()), Err(Error::InvalidReceipt));
    assert_eq!(refused(&|r| r.block_hash = zero.clone()), Err(Error::InvalidReceipt));
    assert_eq!(refused(&|r| r.block_number = 0), Err(Error::InvalidReceipt));
    assert!(refused(&|_| ()).is_ok());
}

#[test]
fn bridge_proposals_expire_and_a_guardian_of_its_own_stays() {
    let w = World::new();
    w.bridge.propose(&Proposal::Validators(validators(&w.env)));
    assert_eq!(w.bridge.pending(&Slot::Validators).unwrap().ready_at, w.now() + 2 * DAY);
    w.wait(9 * DAY + 1);
    assert_eq!(flat(w.bridge.try_activate(&Slot::Validators)), Err(Error::ProposalExpired));
    // A refused call changes nothing, so the expired proposal stays until it is cancelled or replaced.
    w.bridge.cancel(&w.admin, &Slot::Validators);
    assert_eq!(w.bridge.pending(&Slot::Validators), None);

    let (next, guardian) = (account(&w.env, 5), account(&w.env, 6));
    w.bridge.set_guardian(&guardian);
    w.bridge.propose(&Proposal::Admin(next.clone()));
    w.wait(2 * DAY);
    w.bridge.activate(&Slot::Admin);
    assert_eq!((w.bridge.config().admin, w.bridge.config().guardian), (next, guardian));
}
