// Deploys XFN and its bridge to a local Stellar network with ../deploy/deploy.mjs, and moves XFN both ways.
//
// The unit tests run the contracts inside the SDK's simulator. This runs the compiled Wasm on real nodes, with
// classic accounts and trustlines, real fees and resource limits, and the largest validator groups allowed.
// Clocks cannot be moved on a network, so it builds a temporary copy with CONFIG_DELAY cut to 2 seconds.
import { execFile, execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { promisify } from 'node:util';
import { Wallet, hexlify, randomBytes, toBeHex } from '../../protocol/node_modules/ethers/lib.esm/index.js';
import * as p from '../../protocol/protocol.mjs';
import { NETWORKS } from '../deploy/deploy.mjs';

const work = process.env.WORK;
if (!work || !process.env.XDG_CONFIG_HOME) throw new Error('Run this through run.sh.');
const PROJECT = path.resolve(import.meta.dirname, '..');
const NETWORK = NETWORKS.local;
const REMOTE = 1n;
const XFN = 1_000_000n;
const env = {
  ...process.env, STELLAR_RPC_URL: NETWORK.rpc, STELLAR_NETWORK_PASSPHRASE: NETWORK.passphrase, STELLAR_NO_UPDATE_CHECK: '1',
};
const run = async (command, ...args) => (await promisify(execFile)(command, args, { env, maxBuffer: 2 ** 26 })).stdout.trim();
const stellar = (...args) => run('stellar', ...args);

let failures = 0;
const check = (label, ok, detail = '') => {
  if (!ok) failures++;
  console.log(`${ok ? 'ok  ' : 'FAIL'} ${label}${detail === '' ? '' : `  [${detail}]`}`);
};
const sleep = (ms) => new Promise((resolve) => { setTimeout(resolve, ms); });
const now = () => Math.floor(Date.now() / 1000);

// ---------------------------------------------------------------- build
const copy = path.join(work, 'token/stellar');
fs.mkdirSync(copy, { recursive: true });
for (const name of ['protocol', 'controller', 'bridge', 'testkit', 'Cargo.toml', 'Cargo.lock', 'rust-toolchain.toml']) {
  fs.cpSync(path.join(PROJECT, name), path.join(copy, name), { recursive: true });
}
const constants = path.join(copy, 'protocol/src/lib.rs');
const text = fs.readFileSync(constants, 'utf8');
if (!text.includes('CONFIG_DELAY: u64 = 2 * 24 * 60 * 60')) throw new Error('Cannot shorten CONFIG_DELAY');
fs.writeFileSync(constants, text.replace('CONFIG_DELAY: u64 = 2 * 24 * 60 * 60', 'CONFIG_DELAY: u64 = 2'));
execFileSync('stellar', ['contract', 'build', '--optimize', '--locked'], {
  cwd: copy, env: { ...process.env, CARGO_TARGET_DIR: path.join(PROJECT, 'target/integration') }, stdio: 'ignore',
});
const wasm = path.join(PROJECT, 'target/integration/wasm32v1-none/release');

// ---------------------------------------------------------------- accounts and deployment
const names = ['issuer', 'deployer', 'admin', 'alice', 'bob', 'stranger', 'treasury', 'relayer'];
await Promise.all(names.map((name) => stellar('keys', 'generate', name, '--fund')));
const address = Object.fromEntries(await Promise.all(names.map(async (n) => [n, await stellar('keys', 'address', n)])));
const records = path.join(work, 'deployments.json');
const deploy = async (...args) => {
  try {
    return { ok: true, output: await run(process.execPath, path.join(PROJECT, 'deploy/deploy.mjs'), ...args, '--wasm', wasm, '--records', records) };
  } catch (error) { return { ok: false, output: `${error.stdout}${error.stderr}` }; }
};
const tokenArgs = ['token', 'local', '--admin', address.admin, '--issuer', 'issuer', '--deployer', 'deployer'];
const plan = await deploy(...tokenArgs);
check('a plan sends nothing', plan.ok && plan.output.includes('Nothing was sent') && !fs.existsSync(records));
// On the public network the asset's info file has to be online first, because the issuer's home domain is locked
// in with it. XFN_STELLAR_TOML_URL switches that check on here, at an address where nothing answers.
const script = (name) => path.join(PROJECT, 'deploy', name);
const unpublished = await promisify(execFile)(process.execPath,
  [script('deploy.mjs'), ...tokenArgs, '--broadcast', '--wasm', wasm, '--records', records],
  { env: { ...env, XFN_STELLAR_TOML_URL: 'http://127.0.0.1:1/.well-known/stellar.toml' } }).then(() => 'deployed', (error) => error.stderr);
const untouched = await (await fetch(`${NETWORK.horizon}/accounts/${address.issuer}`)).json();
check('nothing is sent while the info file is not published',
  /stellar\.toml/.test(unpublished) && !fs.existsSync(records) && !untouched.home_domain);

// Likewise the build has to be attested by GitHub there (SEP-55). XFN_ATTESTATION_API switches that check on, at
// an address where nothing answers: a build whose attestation cannot be read is not deployed.
const unattested = await promisify(execFile)(process.execPath,
  [script('deploy.mjs'), ...tokenArgs, '--broadcast', '--wasm', wasm, '--records', records],
  { env: { ...env, XFN_ATTESTATION_API: 'http://127.0.0.1:1' } }).then(() => 'deployed', (error) => error.stderr);
check('nothing is sent while the build\'s attestation cannot be read', /attestation/.test(unattested) && !fs.existsSync(records));

// XFN issued before the deployment would exist outside the controller's count, also where no trustline shows it.
await stellar('keys', 'generate', 'early', '--fund');
const earlyIssuer = await stellar('keys', 'address', 'early');
await stellar('tx', 'new', 'create-claimable-balance', '--source-account', 'early', '--asset', `XFN:${earlyIssuer}`,
  '--amount', '10000000', '--claimant', address.alice);
const preissued = await deploy('token', 'local', '--admin', address.admin, '--issuer', 'early', '--deployer', 'deployer',
  '--records', path.join(work, 'early.json'), '--broadcast');
check('an issuer that has issued XFN into a claimable balance is refused', !preissued.ok && /already issued XFN/.test(preissued.output));

const xlm = async (who) => Number((await (await fetch(`${NETWORK.horizon}/accounts/${who}`)).json()).balances.find((b) => b.asset_type === 'native').balance);
const xlmBefore = { deployer: await xlm(address.deployer), issuer: await xlm(address.issuer) };
const deployed = await deploy(...tokenArgs, '--broadcast');
check('the token deploys, passes its checks and locks the issuer', deployed.ok, deployed.ok ? '' : deployed.output);
// What a deployment takes, at this network's fees: a guide to how much XLM the two accounts need.
console.log(`     the token's deployment cost the deployer ${(xlmBefore.deployer - await xlm(address.deployer)).toFixed(4)} XLM and the issuer `
  + `${(xlmBefore.issuer - await xlm(address.issuer)).toFixed(4)} XLM`);
if (!deployed.ok) process.exit(1);
const { token, controller, issuer } = JSON.parse(fs.readFileSync(records, 'utf8')).local.token;
const recordedAt = () => JSON.parse(fs.readFileSync(records, 'utf8')).local.token.transactions ?? {};
check('the record names the transactions that set the home domain, deployed, handed over and locked',
  ['homeDomain', 'controller', 'assetHandover', 'issuerLock'].every((name) => /^[0-9a-f]{64}$/.test(recordedAt()[name] ?? '')), JSON.stringify(recordedAt()));
check('the locked issuer names the home domain', (await (await fetch(`${NETWORK.horizon}/accounts/${issuer}`)).json()).home_domain === 'token.fortisnet.io');
const verify = (...args) => run(process.execPath, script('verify.mjs'), 'local', '--records', records, '--wasm', wasm, ...args)
  .then((output) => ({ ok: true, output }), (error) => ({ ok: false, output: `${error.stdout}${error.stderr}` }));
const verified = await verify();
check('anyone can verify the token without a key', verified.ok && verified.output.includes('Every check passed'),
  verified.ok ? '' : verified.output.slice(-300));

const groups = ['a', 'b'].map(() => Array.from({ length: 16 }, () => Wallet.createRandom()));
const [groupA, groupB] = groups;
const list = (group) => group.map((w) => w.address).join(',');
const bridgeArgs = ['bridge', 'local', '--admin', address.admin, '--deployer', 'deployer', '--remote-chain', String(REMOTE),
  '--validators-a', list(groupA), '--quorum-a', '16', '--validators-b', list(groupB), '--quorum-b', '16', '--broadcast'];
const beforeBridge = await xlm(address.deployer);
const bridged = await deploy(...bridgeArgs);
check('the bridge deploys and passes its checks', bridged.ok, bridged.ok ? '' : bridged.output);
console.log(`     the bridge's deployment cost the deployer ${(beforeBridge - await xlm(address.deployer)).toFixed(4)} XLM`);
if (!bridged.ok) process.exit(1);
const { address: bridge, party } = JSON.parse(fs.readFileSync(records, 'utf8')).local.bridge;

// ---------------------------------------------------------------- helpers
async function call(source, contract, fn, args = {}) {
  const list = Object.entries(args).flatMap(([name, value]) => [`--${name}`, typeof value === 'string' ? value : JSON.stringify(value)]);
  try {
    const output = await stellar('contract', 'invoke', '--id', contract, '--source-account', source, '--send', 'yes', '--', fn, ...list);
    return { ok: true, value: output ? JSON.parse(output) : null };
  } catch (error) {
    return { ok: false, error: /Error\(Contract, #(\d+)\)/.exec(error.stderr)?.[1] ?? error.stderr.slice(error.stderr.indexOf('error:')).slice(0, 600) };
  }
}
const must = async (...args) => {
  const result = await call(...args);
  if (!result.ok) throw new Error(`${args[2]}: ${result.error}`);
  return result.value;
};
const balance = async (who) => BigInt(await must('relayer', token, 'balance', { id: who }));
const horizon = async (route) => (await fetch(`${NETWORK.horizon}${route}`)).json();
const bare = (hex) => hex.slice(2);

/** The other chain, as validators would describe it. */
const remote = { bridge: p.evmParty(`0x${'b1'.repeat(20)}`), token: p.evmParty(`0x${'70'.repeat(20)}`), user: p.evmParty(`0x${'aa'.repeat(20)}`) };
const receipt = (n) => ({ transactionReference: hexlify(randomBytes(32)), index: n, blockNumber: 1000 + n, blockHash: hexlify(randomBytes(32)) });
const toStellarReceipt = (r) => ({
  transaction_reference: bare(r.transactionReference), index: r.index, block_number: r.blockNumber, block_hash: bare(r.blockHash),
});
const toStellarTransfer = (t) => ({
  source_chain_id: Number(t.sourceChainId), source_bridge: bare(t.sourceBridge), source_token: bare(t.sourceToken),
  destination_chain_id: Number(t.destinationChainId), destination_bridge: bare(t.destinationBridge),
  destination_token: bare(t.destinationToken), nonce: bare(toBeHex(t.nonce, 32)), depositor: bare(t.depositor), recipient: bare(t.recipient),
  amount: String(t.amount), minimum_recipient_amount: String(t.minimumRecipientAmount), hashlock: bare(t.hashlock),
  refund_after: t.refundAfter, burn_before: t.burnBefore,
});
function certificate(stage, id, evidence, a, b, signedFor = party) {
  const [epoch, validUntil] = [1, now() + 600];
  const digest = p.attestationDigest({ chainId: NETWORK.chainId, bridge: `0x${signedFor}`, stage, transferId: id, evidence, epoch, validUntil });
  const sign = (group) => p.signDigest(digest, group).map(bare);
  return { epoch, valid_until: validUntil, signatures_a: sign(a), signatures_b: sign(b) };
}
// The 32 bytes in a G... or C... address: base32, without the version byte and the checksum.
function partyOf(strkey) {
  const bits = [...strkey].map((c) => 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567'.indexOf(c).toString(2).padStart(5, '0')).join('');
  return `0x${bits.slice(8, 264).match(/.{8}/g).map((b) => parseInt(b, 2).toString(16).padStart(2, '0')).join('')}`;
}

// ---------------------------------------------------------------- genesis and governance
check('genesis waits for a trustline', !(await call('relayer', controller, 'mint_genesis')).ok);
await Promise.all(['admin', 'alice', 'bob', 'treasury'].map((who) =>
  stellar('tx', 'new', 'change-trust', '--source-account', who, '--line', `XFN:${issuer}`)));
await must('relayer', controller, 'mint_genesis');
check('genesis is 10,000,000 XFN as a classic asset',
  (await horizon(`/accounts/${address.admin}`)).balances.some((b) => b.asset_code === 'XFN' && b.balance === '10000000.0000000'));
check('and is minted once', (await call('relayer', controller, 'mint_genesis')).error === '4');
// Running the deployment again sends nothing and adds the genesis transaction, which anyone could have sent.
const again = await deploy(...tokenArgs, '--broadcast');
const genesis = recordedAt().genesis;
check('a second run finds the genesis mint and records it', again.ok && /^[0-9a-f]{64}$/.test(genesis?.hash ?? '') && genesis.ledger > 0,
  again.ok ? JSON.stringify(genesis ?? null) : again.output.slice(-300));
const issue = await stellar('tx', 'new', 'payment', '--source-account', 'issuer', '--destination', address.alice,
  '--asset', `XFN:${issuer}`, '--amount', '10000000').then(() => 'sent', (error) => error.stderr);
check('the locked issuer cannot issue any more', /bad_?auth/i.test(issue), issue.match(/\w*bad_?auth\w*/i)?.[0] ?? issue.slice(0, 200));
check('nobody else can mint with the asset contract', !(await call('admin', token, 'mint', { to: address.admin, amount: '1' })).ok);

await must('admin', controller, 'propose', { proposal: { Chain: [Number(REMOTE), p.EVM] } });
await must('admin', controller, 'propose', { proposal: { BridgeMinter: bridge } });
await sleep(4000);
await must('relayer', controller, 'activate', { slot: { Chain: Number(REMOTE) } });
await must('relayer', controller, 'activate', { slot: 'BridgeMinter' });
// Lowering the limit for one mint withdraws a raise that was waiting, as on the other chains.
await must('admin', controller, 'propose', { proposal: { MaxBridgeMint: String(2_000_000n * XFN) } });
await must('admin', controller, 'lower_max_bridge_mint', { limit: String(900_000n * XFN) });
check('lowering the mint limit withdraws the raise that was waiting',
  (await must('relayer', controller, 'pending', { slot: 'MaxBridgeMint' })) === null);
// A treasury is named at once; a higher fee is announced and waits, like every change that takes from holders.
await must('admin', controller, 'set_bridge_fee', { fee_bps: 0, treasury: JSON.stringify(address.treasury) });
check('a higher bridge fee cannot be set at once',
  (await call('admin', controller, 'set_bridge_fee', { fee_bps: 200, treasury: JSON.stringify(address.treasury) })).error === '24');
await must('admin', controller, 'propose', { proposal: { BridgeFee: 200 } });
await sleep(4000);
await must('relayer', controller, 'activate', { slot: 'BridgeFee' });
await must('admin', bridge, 'set_counterpart', { bridge: bare(remote.bridge), token: bare(remote.token) });
await stellar('tx', 'new', 'payment', '--source-account', 'admin', '--destination', address.alice,
  '--asset', `XFN:${issuer}`, '--amount', String(1_000n * XFN * 10n));
check('XFN moves like any classic asset', (await balance(address.alice)) === 1_000n * XFN * 10n);

// ---------------------------------------------------------------- leaving Stellar
const secret = hexlify(randomBytes(32));
const lock = (seconds, amount) => must('alice', bridge, 'lock', {
  depositor: address.alice, recipient: bare(remote.user), amount: String(amount), minimum_recipient_amount: '0',
  hashlock: bare(p.hashlockOf(secret)), refund_after: now() + seconds, burn_before: now() + 2 * seconds,
});
const shortId = await lock(30, 50n * XFN);
const shortLocked = Date.now();
const id = await lock(600, 100n * XFN);
const { transfer } = await must('relayer', bridge, 'deposit', { transfer_id: id });
check('the transfer ID is the one the EVM bridge computes', `0x${id}` === p.transferId({
  sourceChainId: NETWORK.chainId, sourceBridge: `0x${party}`, sourceToken: partyOf(token), destinationChainId: REMOTE,
  destinationBridge: remote.bridge, destinationToken: remote.token, nonce: 1, depositor: partyOf(address.alice),
  recipient: remote.user, amount: 100n * XFN, minimumRecipientAmount: 0, hashlock: p.hashlockOf(secret),
  refundAfter: transfer.refund_after, burnBefore: transfer.burn_before,
}));
const registry = receipt(1);
await must('relayer', bridge, 'mark_processing', {
  transfer_id: id, registry_receipt: toStellarReceipt(registry),
  certificate: certificate('REGISTRY_FINALIZED', `0x${id}`, p.receiptHash(registry), groupA, []),
});
const supply = async () => BigInt(await must('relayer', controller, 'supply'));
const before = await supply();
await must('relayer', bridge, 'burn', {
  transfer_id: id, preimage: bare(secret), certificate: certificate('AUTHORIZE_BURN', `0x${id}`, p.receiptHash(registry), [], groupB),
});
check('an outbound transfer is burned', before - (await supply()) === 100n * XFN && (await balance(controller)) === 0n);

// ---------------------------------------------------------------- arriving on Stellar
const incoming = (who, nonce) => ({
  sourceChainId: REMOTE, sourceBridge: remote.bridge, sourceToken: remote.token, destinationChainId: NETWORK.chainId,
  destinationBridge: `0x${party}`, destinationToken: partyOf(token), nonce, depositor: remote.user, recipient: partyOf(who),
  amount: 100n * XFN, minimumRecipientAmount: 98n * XFN, hashlock: p.hashlockOf(secret), refundAfter: now() + 600, burnBefore: now() + 1200,
});
const register = (t) => {
  const r = receipt(2);
  return call('relayer', bridge, 'register', {
    transfer: toStellarTransfer(t), lock_receipt: toStellarReceipt(r),
    certificate: certificate('LOCK_FINALIZED', p.transferId(t), p.receiptHash(r), groupA, []),
  });
};
check('a recipient without a trustline is refused before the source burn', (await register(incoming(address.stranger, 1))).error === '12');
check('and so is the issuer, which would destroy it', (await register(incoming(issuer, 1))).error === '12');
check('and an amount above the limit for one mint', (await register({ ...incoming(address.bob, 1), amount: 1_000_001n * XFN })).error === '4');
await must('admin', controller, 'pause', { caller: address.admin });
check('and any transfer while mints are paused', (await register(incoming(address.bob, 1))).error === '17');
await must('admin', controller, 'unpause');
// As large as the numbers of chains that use a hash.
const arriving = incoming(address.bob, 2n ** 256n - 1n);
const registered = await register(arriving);
check('a recipient who can be paid is registered', registered.ok, registered.error);
const burn = receipt(3);
const mint = (a, b) => call('relayer', bridge, 'mint', {
  transfer: toStellarTransfer(arriving), evidence: { receipt: toStellarReceipt(burn), supply_after_burn: '5' },
  certificate: certificate('BURN_FINALIZED', p.transferId(arriving), p.evidenceHash(burn, 5), a, b),
});
check('group A alone cannot mint', (await mint(groupA, [])).error === '9');
const minted = await mint(groupA, groupB);
check('32 signatures fit in one transaction and mint', minted.ok, minted.error);
check('the recipient gets it less the 2% fee, the treasury the rest',
  (await balance(address.bob)) === 980n * XFN && (await balance(address.treasury)) === 20n * XFN);
check('a burn is minted once', (await mint(groupA, groupB)).error === '7');

// ---------------------------------------------------------------- replacing the bridge
// Registered at the old bridge and burned on the other chain, but not minted when the bridge is replaced.
const stranded = incoming(address.bob, 7);
const strandedAt = await register(stranded);
check('another transfer is on its way to the old bridge', strandedAt.ok, strandedAt.error);
const all = JSON.parse(fs.readFileSync(records, 'utf8'));
all.local.previousBridge = all.local.bridge;
delete all.local.bridge;
fs.writeFileSync(records, JSON.stringify(all));
const replaced = await deploy(...bridgeArgs);
check('a new bridge deploys knowing the one it replaces', replaced.ok, replaced.ok ? '' : replaced.output);
if (!replaced.ok) process.exit(1);
const next = JSON.parse(fs.readFileSync(records, 'utf8')).local.bridge;
const known = await must('relayer', next.address, 'predecessor');
check('it names the old bridge and the bridge that one was paired with',
  known?.bridge === party && known.counterpart === bare(remote.bridge) && next.address !== bridge);
await must('admin', next.address, 'set_counterpart', { bridge: bare(p.evmParty(`0x${'b2'.repeat(20)}`)), token: bare(remote.token) });
await must('admin', controller, 'propose', { proposal: { BridgeMinter: next.address } });
await sleep(4000);
await must('relayer', controller, 'activate', { slot: 'BridgeMinter' });

const strandedBurn = receipt(4);
const finish = (contract, fn, signedFor) => call('relayer', contract, fn, {
  transfer: toStellarTransfer(stranded), evidence: { receipt: toStellarReceipt(strandedBurn), supply_after_burn: '5' },
  certificate: certificate('BURN_FINALIZED', p.transferId(stranded), p.evidenceHash(strandedBurn, 5), groupA, groupB, signedFor),
});
const bobBefore = await balance(address.bob);
check('the old bridge can no longer mint', !(await finish(bridge, 'mint', party)).ok && (await balance(address.bob)) === bobBefore);
check('what was signed for the old bridge does not move the new one', (await finish(next.address, 'mint_inherited', party)).error === '10');
const inherited = await finish(next.address, 'mint_inherited', next.party);
check('the new bridge mints what was burned for the old one',
  inherited.ok && (await balance(address.bob)) - bobBefore === 980n * XFN, inherited.error ?? '');
check('and mints it once', !(await finish(next.address, 'mint_inherited', next.party)).ok && (await balance(address.bob)) - bobBefore === 980n * XFN);

// ---------------------------------------------------------------- refund
// From the old bridge, which was replaced above.
const beforeRefund = await balance(address.alice);
// Replacing the bridge can take longer than the deadline; then this first attempt is already the refund.
const early = await call('relayer', bridge, 'refund', { transfer_id: shortId });
check('a refund has to wait', early.error === '6' || (early.ok && Date.now() - shortLocked > 28_000), early.error ?? '');
if (!early.ok) {
  await sleep(Math.max(0, 36_000 - (Date.now() - shortLocked)));
  await must('relayer', bridge, 'refund', { transfer_id: shortId });
}
check('an unused transfer is refunded in full', (await balance(address.alice)) - beforeRefund === 500n * XFN);
check('nothing is left in escrow', (await balance(bridge)) === 0n);

// ---------------------------------------------------------------- the network's own liquidity pool
// A classic asset trades in Stellar's built-in pool without any help from the controller. The pool is opened once
// and added to with the two scripts of ../deploy, from the account that holds the genesis supply.
const poolScript = (name, ...args) => run(process.execPath, script(name), 'local', '--records', records, '--deployer', 'admin', ...args)
  .then((output) => ({ ok: true, output }), (error) => ({ ok: false, output: `${error.stdout}${error.stderr}` }));
const poolRecord = () => JSON.parse(fs.readFileSync(records, 'utf8')).local.pool;
const reserves = async () => {
  const found = (await horizon(`/liquidity_pools?reserves=native,XFN:${issuer}`))._embedded.records[0];
  return Object.fromEntries((found?.reserves ?? []).map((r) => [r.asset === 'native' ? 'xlm' : 'xfn', r.amount]));
};
const settled = async (wanted) => {
  for (let i = 0; i < 20; i++) {
    const now = await reserves();
    if (now.xlm === wanted.xlm && now.xfn === wanted.xfn) return true;
    await sleep(1500);
  }
  return JSON.stringify(await reserves());
};
const existing = async () => {
  const a = (await horizon(`/assets?asset_code=XFN&asset_issuer=${issuer}`))._embedded.records[0];
  const units = (text) => BigInt(text.replace('.', ''));
  return Object.values(a.balances).reduce((sum, b) => sum + units(b), 0n) + units(a.liquidity_pools_amount);
};
const supplyBefore = await existing();
const poolPlan = await poolScript('deployer_create_pool.mjs', '--xfn', '100', '--xlm', '100');
check('the plan for the pool sends nothing', poolPlan.ok && poolPlan.output.includes('Nothing was sent') && !poolRecord());
const poolOpened = await poolScript('deployer_create_pool.mjs', '--xfn', '100', '--xlm', '100', '--broadcast');
const deposited = poolOpened.ok ? await settled({ xlm: '100.0000000', xfn: '100.0000000' }) : poolOpened.output.slice(-400);
check('the pool of XFN and XLM is opened with a first deposit', deposited === true, deposited === true ? '' : deposited);
const onNetwork = (await horizon(`/liquidity_pools?reserves=native,XFN:${issuer}`))._embedded.records[0];
check('the record names the pool the network has, and the first deposit', poolRecord()?.id === onNetwork.id && poolRecord().account === address.admin
  && poolRecord().deposits.length === 1 && /^[0-9a-f]{64}$/.test(poolRecord().trustlineTransaction ?? ''), JSON.stringify(poolRecord() ?? null).slice(0, 300));
const poolTwice = await poolScript('deployer_create_pool.mjs', '--xfn', '1', '--xlm', '1', '--broadcast');
check('the pool is opened only once', !poolTwice.ok && /already has the pool/.test(poolTwice.output) && (await settled({ xlm: '100.0000000', xfn: '100.0000000' })) === true);
const poolId = poolRecord().address;
const swap = (send, receive) => stellar('tx', 'new', 'path-payment-strict-send', '--source-account', 'admin', '--send-asset', send,
  '--send-amount', '10000000', '--destination', address.admin, '--dest-asset', receive, '--dest-min', '1');
await swap('native', `XFN:${issuer}`);
const bought = await settled({ xlm: '101.0000000', xfn: '99.0128420' });
check('XLM is swapped for XFN in the pool, at its 0.3% fee', bought === true, bought === true ? '' : bought);
await swap(`XFN:${issuer}`, 'native');
const sold = await settled({ xlm: '99.9931291', xfn: '100.0128420' });
check('and XFN for XLM', sold === true, sold === true ? '' : sold);
// Adding to the pool takes both assets at the price it has, which the swaps have moved off one to one.
const toppedUp = await poolScript('deployer_topup_pool.mjs', '--xfn', '50', '--broadcast');
const after = toppedUp.ok ? await settled({ xlm: '149.9832739', xfn: '150.0128420' }) : toppedUp.output.slice(-400);
check('the pool is topped up with XFN and the XLM that goes with it, at its own price', after === true, after === true ? '' : after);
check('and the deposit is recorded', poolRecord().deposits.length === 2 && poolRecord().deposits[1].xfn === '500000000', JSON.stringify(poolRecord().deposits[1] ?? null));
const stranger = await run(process.execPath, script('deployer_topup_pool.mjs'), 'local', '--records', records, '--deployer', 'alice', '--xfn', '1', '--broadcast')
  .then(() => 'added', (error) => error.stderr);
check('only the account that opened the pool tops it up', /was opened by/.test(stranger));
check('XFN in the pool is counted, and no XFN is made or lost by trading', (await existing()) === supplyBefore && supplyBefore === (await supply()) * 10n);
const shares = BigInt((await horizon(`/accounts/${address.admin}`)).balances.find((b) => b.asset_type === 'liquidity_pool_shares').balance.replace('.', ''));
await stellar('tx', 'new', 'liquidity-pool-withdraw', '--source-account', 'admin', '--liquidity-pool-id', poolId,
  '--amount', String(shares), '--min-amount-a', '1', '--min-amount-b', '1');
const withdrawn = await settled({ xlm: '0.0000000', xfn: '0.0000000' });
check('the liquidity is withdrawn in full', withdrawn === true && (await existing()) === supplyBefore, withdrawn === true ? '' : withdrawn);

const atTheEnd = await verify('--admin', address.admin, '--bridge', next.address);
check('the token still verifies, with the new bridge as the one that can mint', atTheEnd.ok, atTheEnd.ok ? '' : atTheEnd.output.slice(-300));
check('and verification fails for another bridge than the one expected', !(await verify('--bridge', 'none')).ok);

console.log(failures ? `\n${failures} check(s) failed` : '\nall checks passed');
process.exit(failures ? 1 : 0);
