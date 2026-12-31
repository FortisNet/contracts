// Issues XFN on a private Cardano network with ../deploy/deploy.mjs and moves it both ways, signing with 32 validators.
// The network is a real node with the main network's protocol rules. The scripts are the real ones too, except that
// proposals wait seconds instead of two days; run.sh builds them.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { Constr, Data, Kupmios, Lucid, credentialToAddress, generatePrivateKey, getAddressDetails, scriptFromNative, validatorToScriptHash } from '@lucid-evolution/lucid';
import { Wallet, hexlify, randomBytes } from 'ethers';
import * as p from '../../protocol/protocol.mjs';
import { NETWORKS, load, main as deploy, send } from '../deploy/deploy.mjs';
import { KEY_NAME, SEED_NAME, addressOf, makeWallet } from '../deploy/wallet.mjs';
import * as x from '../src/xfn.mjs';

const work = process.env.WORK;
if (!work || !process.env.XFN_TEST_BLUEPRINT) throw new Error('Run this through run.sh.');
const { chainId } = NETWORKS.local;
const XFN = 1_000_000n;
// This network cannot tell the time far ahead, because its epochs are short.
x.settings.windowMinutes = 1.5;
let failures = 0;
const check = (label, ok, detail = '') => {
  if (!ok) failures++;
  console.log(`${ok ? 'ok  ' : 'FAIL'} ${label}${detail === '' ? '' : `  [${detail}]`}`);
};
const reason = async (action) => { try { await action(); return 'accepted'; } catch (error) { return `${error.message} ${error.cause?.message ?? ''}`; } };
const refused = async (label, action, because) => {
  const text = await reason(action);
  check(label, because.test(text), because.test(text) ? '' : text.slice(0, 400));
};

// ---------------------------------------------------------------- network and accounts
const genesis = await (await fetch(process.env.GENESIS_URL)).json();
const slotConfig = { zeroTime: Date.parse(genesis.systemStart), zeroSlot: 0, slotLength: genesis.slotLength * 1000 };
const provider = new Kupmios(process.env.KUPO_URL, process.env.OGMIOS_URL);
const open = async (key) => {
  const lucid = await Lucid(provider, 'Custom', { slotConfig });
  if (key) lucid.selectWallet.fromPrivateKey(key);
  return lucid;
};
const names = ['admin', 'alice', 'relayer', 'stranger', 'successor'];
const keys = Object.fromEntries(names.map((name) => [name, generatePrivateKey()]));
const wallets = Object.fromEntries(await Promise.all(names.map(async (name) => [name, await open(keys[name])])));
const addresses = Object.fromEntries(await Promise.all(names.map(async (name) => [name, await wallets[name].wallet().address()])));
for (const name of names) {
  const topUp = async () => (await (await fetch(process.env.FAUCET_URL, {
    method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ address: addresses[name], adaAmount: 1000 }),
  })).json()).status;
  assert.ok(await topUp(), 'funding an account');
  while ((await wallets[name].wallet().getUtxos()).length === 0) await new Promise((r) => { setTimeout(r, 300); });
  // Several outputs: some transactions need one for themselves, or as collateral.
  let split = wallets[name].newTx();
  for (let i = 0; i < 4; i++) split = split.pay.ToAddress(addresses[name], { lovelace: 200_000_000n });
  await send(wallets[name], split);
}
const { admin, alice, relayer, stranger, successor } = wallets;
const credential = (address) => getAddressDetails(address).paymentCredential;
// A staked address, as most wallets have. Nobody needs its keys here.
const bob = credentialToAddress('Custom', { type: 'Key', hash: 'b0'.repeat(28) }, { type: 'Key', hash: '57'.repeat(28) });
const treasury = credentialToAddress('Custom', { type: 'Key', hash: '7e'.repeat(28) });
/** The wall clock of the ledger, in seconds. */
const now = () => Math.floor(Date.now() / 1000);
const until = async (seconds) => { while (now() < seconds + 2) await new Promise((r) => { setTimeout(r, 500); }); };

// ---------------------------------------------------------------- deployment
const groups = { a: Array.from({ length: 16 }, () => Wallet.createRandom()), b: Array.from({ length: 16 }, () => Wallet.createRandom()) };
const keysOf = (group) => group.map((w) => w.signingKey.compressedPublicKey);
const keyFile = path.join(work, 'deployer.sk');
fs.writeFileSync(keyFile, `${keys.relayer}\n`, { mode: 0o600 });
const records = path.join(work, 'deployments.json');
const run = async (command, ...extra) => {
  const lines = [];
  const print = console.log;
  console.log = (...args) => lines.push(args.join(' '));
  try {
    await deploy([command, 'local', '--key-file', keyFile, '--records', records, ...extra], { slotConfig });
  } catch (error) { lines.push(`ERROR ${error.stack} ${error.cause ?? ''}`); } finally { console.log = print; }
  return lines.join('\n');
};
const token = ['--admin', addresses.admin];
// A deployer with nothing is told what is missing before anything is sent or recorded.
const poorFile = path.join(work, 'poor.sk');
fs.writeFileSync(poorFile, `${generatePrivateKey()}\n`, { mode: 0o600 });
const poor = [];
const printed = console.log;
console.log = (...args) => poor.push(args.join(' '));
await deploy(['token', 'local', '--key-file', poorFile, '--records', records, ...token, '--broadcast'], { slotConfig }).catch((error) => poor.push(error.message));
console.log = printed;
const isToldSo = /NOT ENOUGH/.test(poor.join('\n')) && /holds 0 ada and needs about \d+(\.\d)? ada/.test(poor.join('\n')) && !fs.existsSync(records);
check('a deployer without ada is told how much is missing', isToldSo, isToldSo ? '' : poor.join(' | ').slice(-300));
check('a plan sends nothing', (await run('token', ...token)).includes('Nothing was sent') && !fs.existsSync(records));
const issued = await run('token', ...token, '--broadcast');
check('issues XFN and passes its checks', issued.includes('XFN is '), issued.includes('XFN is ') ? '' : issued);
if (failures) process.exit(1);
check('refuses to issue a second XFN', (await run('token', ...token, '--broadcast')).includes('already issued'));

// A wallet of seed words, as deploy/wallet.mjs makes it, deploys without a key file and administers what it deploys.
const walletFile = path.join(work, 'wallet.env');
const ownWallet = makeWallet(walletFile);
const ownAddress = addressOf(ownWallet, 'Custom');
await fetch(process.env.FAUCET_URL, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ address: ownAddress, adaAmount: 500 }) });
while ((await admin.utxosAt(ownAddress)).length === 0) await new Promise((r) => { setTimeout(r, 300); });
const ownRecords = path.join(work, 'own-deployments.json');
const ownLines = [];
Object.assign(process.env, { [SEED_NAME]: ownWallet.seed, [KEY_NAME]: ownWallet.key });
console.log = (...args) => ownLines.push(args.join(' '));
await deploy(['token', 'local', '--records', ownRecords, '--broadcast'], { slotConfig }).catch((error) => ownLines.push(`ERROR ${error.stack}`));
console.log = printed;
delete process.env[SEED_NAME];
delete process.env[KEY_NAME];
const own = fs.existsSync(ownRecords) ? await load(admin, JSON.parse(fs.readFileSync(ownRecords, 'utf8')).local) : null;
const ownState = own && (await x.controllerState(admin, own.controller)).state;
const ownXfn = own ? (await admin.utxosAt(ownAddress)).reduce((sum, { assets }) => sum + (assets[own.controller.hash + x.NAMES.xfn] ?? 0n), 0n) : 0n;
check('the wallet of seed words deploys, administers and holds the genesis supply',
  ownLines.join('\n').includes('XFN is ') && ownState?.admin.hash === credential(ownAddress).hash && ownXfn === 10_000_000n * XFN,
  ownLines.join('\n').includes('XFN is ') ? '' : ownLines.join(' | ').slice(-400));
const bridgeOptions = [
  ...token, '--remote-chain', '1', '--validators-a', keysOf(groups.a).join(','), '--quorum-a', '16',
  '--validators-b', keysOf(groups.b).join(','), '--quorum-b', '16', '--broadcast',
];
const bridged = await run('bridge', ...bridgeOptions);
check('creates the bridge and passes its checks', bridged.includes('Commit'), bridged.includes('Commit') ? '' : bridged);
if (failures) process.exit(1);

const d = await load(admin, JSON.parse(fs.readFileSync(records, 'utf8')).local);
const xfnUnit = d.controller.hash + x.NAMES.xfn;
const total = async (address) => (await admin.utxosAt(address)).reduce((sum, { assets }) => sum + (assets[xfnUnit] ?? 0n), 0n);
const supply = async () => (await x.controllerState(admin, d.controller)).state.supply;
check('the administrator has the genesis supply', await total(addresses.admin) === 10_000_000n * XFN);

// ---------------------------------------------------------------- governance
const change = (lucid, target, what, options) => send(lucid, x.govern(lucid, d, target, what, options));
const counterpart = { bridge: p.evmParty(`0x${'b1'.repeat(20)}`), token: p.evmParty(`0x${'70'.repeat(20)}`), chainType: p.EVM };
await refused('a stranger cannot propose a minter', async () => {
  const tx = await x.govern(stranger, d, 'controller', { propose: { kind: 'minter', value: d.bridge.hash } }, { signer: credential(addresses.stranger) });
  await send(stranger, tx);
}, /by_admin|failed|crashed/i);
await change(admin, 'controller', { propose: { kind: 'minter', value: d.bridge.hash } });
await change(admin, 'bridge', { propose: { kind: 'counterpart', value: counterpart } });
await refused('nothing activates before its time', () => change(stranger, 'controller', { activate: 'minter' }), /validity|slot|outside|interval|OutsideValidity/i);

// Meanwhile, ordinary use of the token.
await send(admin, admin.newTx().pay.ToAddress(addresses.alice, { lovelace: 5_000_000n, [xfnUnit]: 1_000n * XFN }));
check('XFN moves like any native token', await total(addresses.alice) === 1_000n * XFN);
await send(alice, x.holderBurn(alice, d, 10n * XFN));
check('a holder can burn XFN', await total(addresses.alice) === 990n * XFN);
await refused('a holder cannot mint XFN', () => send(alice, x.holderBurn(alice, d, -10n * XFN)), /failed|crashed|quantity/i);
await change(admin, 'controller', { bridgeFee: { bps: 100n, treasury } });

const { state: waiting } = await x.bridgeState(admin, d.bridge);
await until(Number(waiting.pending[0].readyAt) / 1000);
await change(stranger, 'controller', { activate: 'minter' });
await change(stranger, 'bridge', { activate: 'counterpart' });
check('anyone can carry out ready proposals', (await x.bridgeState(admin, d.bridge)).state.counterpart?.bridge === counterpart.bridge);

// ---------------------------------------------------------------- validators
const party = x.partyOf(d.bridge.address);
const everyone = { groupA: keysOf(groups.a), groupB: keysOf(groups.b), quorumA: 16, quorumB: 16 };
let epoch = 1;
const NEEDS = { LOCK_FINALIZED: 'a', REGISTRY_FINALIZED: 'a', AUTHORIZE_BURN: 'b', BURN_FINALIZED: 'ab', REFUND_FINALIZED: 'ab' };
const attest = (stage, id, evidence, { needs = NEEDS[stage], signers = groups, validators = everyone, by = { party, epoch } } = {}) => {
  const validUntil = now() + 3600;
  const digest = p.attestationDigest({ chainId, bridge: by.party, stage, transferId: id, evidence, epoch: by.epoch, validUntil });
  const signatures = Object.fromEntries([...needs].flatMap((g) => signers[g]).map((w) => [w.signingKey.compressedPublicKey, w.signingKey.sign(digest).serialized]));
  return { validUntil, certificate: x.certificate({ validators, needs, epoch: by.epoch, validUntil, signatures }) };
};
const receipt = () => ({ transactionReference: hexlify(randomBytes(32)), index: 2, blockNumber: 77, blockHash: hexlify(randomBytes(32)) });

// ---------------------------------------------------------------- leaving Cardano
const secret = hexlify(randomBytes(32));
const terms = (extra) => ({
  recipient: p.evmParty(`0x${'aa'.repeat(20)}`), amount: 100n * XFN, hashlock: p.hashlockOf(secret), refundAfter: now() + 1800, burnBefore: now() + 3600, ...extra,
});
const lock = async (extra) => {
  const locked = await x.lock(alice, d, terms(extra));
  await send(alice, locked.tx);
  return locked;
};
const out = await lock();
check('locks XFN for another chain', await total(d.bridge.address) === 100n * XFN && await total(addresses.alice) === 890n * XFN);
check('the ledger holds the transfer the ID names', p.transferId((await x.depositOf(relayer, d.bridge, out.id)).deposit.transfer) === out.id);
await refused('nobody can refund before the deadline', () => send(stranger, x.refund(stranger, d, { id: out.id })), /validity|slot|outside|interval/i);
const registry = receipt();
await send(relayer, x.markProcessing(relayer, d, { id: out.id, receipt: registry, ...attest('REGISTRY_FINALIZED', out.id, p.receiptHash(registry)) }));
const authorization = attest('AUTHORIZE_BURN', out.id, p.receiptHash(registry));
await refused('a wrong secret burns nothing', () => x.burn(relayer, d, { id: out.id, preimage: hexlify(randomBytes(32)), ...authorization }), /secret/);
const supplyBefore = await supply();
await send(relayer, x.burn(relayer, d, { id: out.id, preimage: secret, ...authorization }));
check('burns the locked XFN', await total(d.bridge.address) === 0n && await supply() === supplyBefore - 100n * XFN);

// ---------------------------------------------------------------- arriving on Cardano
const arriving = (nonce, extra) => ({
  sourceChainId: 1n, sourceBridge: counterpart.bridge, sourceToken: counterpart.token, destinationChainId: chainId, destinationBridge: party,
  destinationToken: x.tokenParty(d.controller.hash), nonce, depositor: p.evmParty(`0x${'aa'.repeat(20)}`), recipient: x.partyOf(bob), amount: 200n * XFN,
  minimumRecipientAmount: 198n * XFN, hashlock: p.hashlockOf(secret), refundAfter: BigInt(now() + 1800), burnBefore: BigInt(now() + 3600), ...extra,
});
const register = async (transfer, recipient = bob, options = {}) => {
  const id = p.transferId(transfer);
  const lockReceipt = receipt();
  await send(relayer, x.register(relayer, d, { transfer, recipient, lockReceipt, ...attest('LOCK_FINALIZED', id, p.receiptHash(lockReceipt), options) }));
  return id;
};
await refused('the recipient has to be the one in the transfer', () => register(arriving(1n), addresses.stranger), /recipient/);
const minted = new x.Minted();
const mint = async (id, options, burned = receipt()) => {
  return x.mint(relayer, d, { id, receipt: burned, supplyAfterBurn: 5n, minted, ...attest('BURN_FINALIZED', id, p.evidenceHash(burned, 5n), options) });
};
const incoming = arriving(1n);
const first = await register(incoming);
const complete = await (await mint(first)).complete();
const size = complete.toCBOR().length / 2;
// The budget the transaction declares, summed over all its scripts.
const redeemers = JSON.stringify(complete.toTransaction().witness_set().redeemers().to_js_value(), (_, v) => (typeof v === 'bigint' ? String(v) : v));
const sum = (name) => [...redeemers.matchAll(new RegExp(`"${name}":"?(\\d+)`, 'g'))].reduce((all, [, n]) => all + Number(n), 0);
await (await complete.sign.withWallet().complete()).submit().then((hash) => relayer.awaitTx(hash, 1_000));
check('mints with 32 signatures, less the fee', await total(bob) === 198n * XFN && await total(treasury) === 2n * XFN,
  `${size} of 16384 bytes, ${sum('mem')} of 16500000 memory, ${sum('steps')} of 10000000000 steps`);
check('the supply follows', await supply() === supplyBefore + 100n * XFN);
check('the record of mints follows', (await x.controllerState(admin, d.controller)).state.minted === minted.root);
const [arrived] = await admin.utxosAt(bob);
check('the recipient also gets the ada of the registration', arrived.assets.lovelace >= 5_000_000n, `${arrived.assets.lovelace} lovelace`);

await register(incoming);
await refused('a transfer is not minted twice', () => mint(first), /already|exists|present|insert/i);

// With a hashlock of its own, a transfer to an ordinary address, cancelled after the source refunded it.
const short = arriving(2n, { recipient: x.partyOf(addresses.stranger), refundAfter: BigInt(now() + 60), burnBefore: BigInt(now() + 61) });
const cancelled = await register(short, addresses.stranger);

// ---------------------------------------------------------------- refund
const late = await lock({ refundAfter: now() + 60, burnBefore: now() + 61 });
const held = await total(addresses.alice);
const refundReceipt = receipt();
const refunded = attest('REFUND_FINALIZED', cancelled, p.receiptHash(refundReceipt));
await refused('a registration is not cancelled early', () => send(relayer, x.cancelRegistration(relayer, d, { id: cancelled, receipt: refundReceipt, ...refunded })), /validity|slot|outside|interval/i);

// ---------------------------------------------------------------- rotation, handover and multisig, while that waits
const multisig = scriptFromNative({
  type: 'atLeast', required: 2, scripts: ['admin', 'successor', 'stranger'].map((name) => ({ type: 'sig', keyHash: credential(addresses[name]).hash })),
});
const council = { type: 'Script', hash: validatorToScriptHash(multisig) };
await send(admin, admin.newTx().pay.ToAddress(credentialToAddress('Custom', council), { lovelace: 5_000_000n }));
const rotated = { a: groups.a.slice(0, 3), b: groups.b.slice(0, 3) };
const newValidators = { groupA: keysOf(rotated.a), groupB: keysOf(rotated.b), quorumA: 2, quorumB: 2 };
// The largest state there can be, then a second proposal that takes the first one's place.
await change(admin, 'bridge', { propose: { kind: 'validators', value: { ...everyone, quorumA: 9 } } });
await change(admin, 'bridge', { propose: { kind: 'validators', value: newValidators } });
check('a new proposal replaces the waiting one', (await x.bridgeState(admin, d.bridge)).state.pending.length === 1);
await change(admin, 'controller', { propose: { kind: 'admin', value: council } });
await change(admin, 'controller', { propose: { kind: 'maxBridgeMint', value: 2_000_000n * XFN } });
await change(admin, 'controller', { cancel: 'maxBridgeMint' });
await change(admin, 'controller', { paused: true });
const pausedId = await register(arriving(3n));
const burned = receipt();
await refused('nothing is minted while paused', () => send(relayer, mint(pausedId, {}, burned)), /paused|failed|crashed/i);
await minted.remove(pausedId, x.burnIdOf(1n, burned));

const { state: { pending: [proposed] } } = await x.controllerState(admin, d.controller);
await until(Number(proposed.readyAt) / 1000);
await change(stranger, 'bridge', { activate: 'validators' });
await refused('certificates of the old validators are void', () => send(relayer, mint(pausedId, {}, burned)), /failed|crashed/i);
await minted.remove(pausedId, x.burnIdOf(1n, burned));
epoch = 2;

const cosigned = async (target, what) => {
  const building = await x.govern(admin, d, target, what, { nativeScript: multisig });
  return send(admin, building.addSignerKey(credential(addresses.successor).hash).addSignerKey(credential(addresses.admin).hash), keys.successor);
};
await cosigned('controller', { activate: 'admin' });
check('a multisig script takes over the administration', (await x.controllerState(admin, d.controller)).state.admin.hash === council.hash);
await refused('the old administrator has no rights left', async () => {
  const building = x.govern(admin, d, 'controller', { paused: false }, { signer: credential(addresses.admin) });
  await send(admin, building);
}, /by_admin|failed|crashed/i);
await cosigned('controller', { paused: false });
await send(relayer, mint(pausedId, { signers: rotated, validators: newValidators }, burned));
check('two of three new validators in each group mint', await total(bob) === 396n * XFN);

// ---------------------------------------------------------------- the end of the transfers that were left
await until(Number(late.transfer.refundAfter) + 1);
await send(stranger, x.refund(stranger, d, { id: late.id }));
check('anyone can refund the depositor after the deadline', await total(addresses.alice) === held + 100n * XFN);
const again = attest('REFUND_FINALIZED', cancelled, p.receiptHash(refundReceipt), { signers: rotated, validators: newValidators });
await until(Number(short.burnBefore) + 1);
await send(relayer, x.cancelRegistration(relayer, d, { id: cancelled, receipt: refundReceipt, ...again }));
check('a registration is cancelled after a refund there', (await reason(() => x.registrationOf(relayer, d.bridge, cancelled))).includes('Not found'));

// ---------------------------------------------------------------- mistakes
const lost = await send(alice, alice.newTx().pay.ToContract(d.controller.address, undefined, { lovelace: 3_000_000n, [xfnUnit]: 5n * XFN }));
const [stuck] = (await admin.utxosAt(d.controller.address)).filter(({ txHash }) => txHash === lost);
await refused('a stranger cannot take XFN sent to the script', async () => {
  const { utxo } = await x.controllerState(stranger, d.controller);
  await send(stranger, stranger.newTx().readFrom([utxo, d.refs.controller]).collectFrom([stuck], Data.to(new Constr(10, []))).addSignerKey(credential(addresses.stranger).hash));
}, /failed|crashed/i);
const recovering = await x.recover(admin, d, 'controller', stuck, { nativeScript: multisig });
await send(admin, recovering.addSignerKey(credential(addresses.successor).hash).addSignerKey(credential(addresses.admin).hash), keys.successor);
check('the administrator can', !(await admin.utxosAt(d.controller.address)).some(({ txHash }) => txHash === lost));

// ---------------------------------------------------------------- a new bridge takes over
const current = { signers: rotated, validators: newValidators, by: { party, epoch } };
// Under way when the bridge is replaced: one transfer that is burned on the other chain, and one that is locked here.
const underWay = arriving(4n);
const underWayId = await register(underWay, bob, current);
const stranded = await lock({ refundAfter: now() + 120, burnBefore: now() + 121 });
const registryThere = receipt();
await send(relayer, x.markProcessing(relayer, d, { id: stranded.id, receipt: registryThere, ...attest('REGISTRY_FINALIZED', stranded.id, p.receiptHash(registryThere), current) }));
// Nothing new sets out for a bridge that is about to be replaced.
await change(admin, 'bridge', { closed: true });
check('the bridge closes', (await x.bridgeState(admin, d.bridge)).state.closed === true);
await refused('a closed bridge locks nothing', () => lock(), /closed to new transfers/);
await refused('a closed bridge registers nothing', () => register(arriving(6n), bob, current), /closed to new transfers/);
const recorded = JSON.parse(fs.readFileSync(records, 'utf8'));
const { bridge: previousBridge, ...kept } = recorded.local;
fs.writeFileSync(records, JSON.stringify({ ...recorded, local: { ...kept, previousBridge } }));
const replacing = await run('bridge', ...bridgeOptions);
check('creates a second bridge', replacing.includes('Commit'), replacing.includes('Commit') ? '' : replacing);
const d2 = await load(admin, JSON.parse(fs.readFileSync(records, 'utf8')).local);
check('the new bridge knows the one it replaces', d2.previous.bridge.hash === d.bridge.hash && d2.bridge.hash !== d.bridge.hash
  && d2.bridge.predecessor.bridge === party && d2.bridge.predecessor.counterpart === counterpart.bridge);
const d1 = d2.previous;
const counterpart2 = { ...counterpart, bridge: p.evmParty(`0x${'b2'.repeat(20)}`) };
await cosigned('controller', { propose: { kind: 'minter', value: d2.bridge.hash } });
await send(admin, x.govern(admin, d2, 'bridge', { propose: { kind: 'counterpart', value: counterpart2 } }));
const { state: { pending: [pairing] } } = await x.bridgeState(admin, d2.bridge);
await until(Number(pairing.readyAt) / 1000);
await change(stranger, 'controller', { activate: 'minter' });
await send(stranger, x.govern(stranger, d2, 'bridge', { activate: 'counterpart' }));
check('the new bridge is appointed', (await x.controllerState(admin, d.controller)).state.minter === d2.bridge.hash);

// The burn on the other chain is final only now. The old bridge has the registration but no right to mint.
const burnedThere = receipt();
await refused('the old bridge mints nothing', () => send(relayer, mint(underWayId, current, burnedThere)), /failed|crashed/i);
await minted.remove(underWayId, x.burnIdOf(1n, burnedThere));
// The new bridge has its own validators, all 32 of them, in its first epoch.
const heir = { by: { party: x.partyOf(d2.bridge.address), epoch: 1 } };
const inherit = (transfer, burned, recipient = bob) => x.mintInherited(relayer, d2, {
  transfer, recipient, receipt: burned, supplyAfterBurn: 5n, minted,
  ...attest('BURN_FINALIZED', p.transferId(transfer), p.evidenceHash(burned, 5n), heir),
});
await refused('the new bridge takes nothing that was not for the old one', () => inherit(arriving(7n, { destinationBridge: heir.by.party }), receipt()), /Not a transfer for the bridge/);
const before = await total(bob);
await send(relayer, inherit(underWay, burnedThere));
check('the new bridge mints what was burned for the old one', await total(bob) === before + 198n * XFN);
check('the record of mints follows', (await x.controllerState(admin, d.controller)).state.minted === minted.root);
await refused('and only once', () => inherit(underWay, receipt()), /already|exists|present|insert/i);
await refused('the old bridge burns nothing', () => send(relayer, x.burn(relayer, d1, {
  id: stranded.id, preimage: secret, ...attest('AUTHORIZE_BURN', stranded.id, p.receiptHash(registryThere), current),
})), /failed|crashed/i);
const holding = await total(addresses.alice);
await until(Number(stranded.transfer.burnBefore) + 1);
await send(stranger, x.refund(stranger, d1, { id: stranded.id }));
check('what is locked in the old bridge is refunded', await total(addresses.alice) === holding + 100n * XFN && await total(d.bridge.address) === 0n);

// ---------------------------------------------------------------- announcing
const beforeAnnouncing = (await x.controllerState(admin, d.controller)).state;
await cosigned('controller', { announce: { say: 'XFN is registered', label: 867, content: { registered: 'XFN', by: 'the administrator' } } });
check('the administrator announces, and nothing changes', JSON.stringify((await x.controllerState(admin, d.controller)).state, (_, v) => (typeof v === 'bigint' ? String(v) : v))
  === JSON.stringify(beforeAnnouncing, (_, v) => (typeof v === 'bigint' ? String(v) : v)));
await refused('nobody else announces', async () => {
  await send(stranger, x.govern(stranger, d, 'controller', { announce: 'a stranger says so' }, { signer: credential(addresses.stranger) }));
}, /failed|crashed/i);

// ---------------------------------------------------------------- what cannot go missing
await refused('not even the administrator takes a published script', async () => {
  // The bridge's script is kept at the controller's address too.
  const taking = await x.recover(admin, d, 'controller', d2.refs.bridge, { nativeScript: multisig });
  await send(admin, taking.addSignerKey(credential(addresses.successor).hash).addSignerKey(credential(addresses.admin).hash), keys.successor);
}, /failed|crashed/i);
check('every script is still published', (await run('publish')).includes('Every script is published'));
const rebuilt = await x.rebuildMinted(admin, d.controller, process.env.KUPO_URL);
check('the record of mints is rebuilt from the ledger alone', rebuilt.root === minted.root && rebuilt.root === (await x.controllerState(admin, d.controller)).state.minted);
await cosigned('controller', { paused: true });
await refused('pausing what is paused changes nothing', () => cosigned('controller', { paused: true }), /failed|crashed/i);
await cosigned('controller', { paused: false });

// ---------------------------------------------------------------- everything adds up
const circulating = (await Promise.all([...Object.values(addresses), bob, treasury, d.bridge.address, d2.bridge.address, d.controller.address].map(total)))
  .reduce((a, b) => a + b, 0n);
check('all XFN is accounted for', circulating === await supply() - 10n * XFN, `${circulating / XFN} XFN`);
assert.equal(failures, 0, `${failures} checks failed`);
console.log('\nall checks passed');
