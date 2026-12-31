// Deploys XFN and its bridge to a private Algorand network with ../deploy/deploy.mjs, and moves XFN both ways.
//
// This is the contracts' whole test: it runs the committed programs on a real node, with real fees, storage deposits
// and limits. The node's clock can be moved, so the two-day delay is the real one. The other chain is simulated.
import child from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { promisify } from 'node:util';
import { Config, algo, microAlgos } from '@algorandfoundation/algokit-utils';
import algosdk from 'algosdk';
import { Wallet, getBytes, hexlify, randomBytes, toBeHex } from 'ethers';
import * as p from '../../protocol/protocol.mjs';
import { create } from '../deploy/deploy.mjs';
import { render } from '../deploy/metadata.mjs';
import { AppClient } from '@algorandfoundation/algokit-utils/types/app-client';
import { AlgorandClient, BRIDGE, CONTROLLER, STORAGE, Xfn, addressOf, certificate, group, partyOf } from '../src/xfn.mjs';

const token = process.env.TOKEN;
if (!token) throw new Error('Run this through run.sh.');
const ALGOD = 'http://127.0.0.1:14001';
const REMOTE = 1n;
const UNIT = 1_000_000n;
const DAY = 86_400;
const DEPLOY = path.resolve(import.meta.dirname, '../deploy/deploy.mjs');

// Refused calls are expected here, and the client would log every one.
Config.configure({ logger: Object.fromEntries(['verbose', 'debug', 'info', 'warn', 'error'].map((level) => [level, () => {}])) });

let failures = 0;
const check = (label, ok, detail = '') => {
  if (!ok) failures++;
  console.log(`${ok ? 'ok  ' : 'FAIL'} ${label}${detail === '' ? '' : `  [${detail}]`}`);
};
/** The call must fail, and for the reason given. */
const refused = async (label, reason, attempt) => {
  try {
    await attempt();
    check(label, false, 'it was accepted');
  } catch (error) {
    const text = `${error.message} ${error.stack}`;
    check(label, text.includes(reason), text.includes(reason) ? '' : error.message.slice(0, 300));
  }
};

// ---------------------------------------------------------------- network and accounts
const algorand = AlgorandClient.fromConfig({
  algodConfig: { server: 'http://127.0.0.1', port: 14001, token }, kmdConfig: { server: 'http://127.0.0.1', port: 14002, token },
});
algorand.setSuggestedParamsCacheTimeout(0);
const dispenser = await algorand.account.localNetDispenser();
const accounts = Object.fromEntries(['deployer', 'admin', 'admin2', 'alice', 'bob', 'relayer', 'stranger', 'treasury', 'pauser'].map((n) => [n, algosdk.generateAccount()]));
const address = {};
for (const [name, account] of Object.entries(accounts)) {
  address[name] = account.addr.toString();
  algorand.setSigner(account.addr, algosdk.makeBasicAccountTransactionSigner(account));
  await algorand.send.payment({ sender: dispenser.addr, receiver: account.addr, amount: algo(100), suppressLog: true });
}
let ticks = 0;
const block = () => algorand.send.payment({ sender: dispenser.addr, receiver: dispenser.addr, amount: algo(0), note: `tick ${ticks++}`, suppressLog: true });
const offset = async (seconds) => {
  const response = await fetch(`${ALGOD}/v2/devmode/blocks/offset/${seconds}`, { method: 'POST', headers: { 'X-Algo-API-Token': token } });
  if (!response.ok) throw new Error(`The clock did not move: ${await response.text()}`);
};
/** A contract sees the time of the block before its own. */
const wait = async (seconds) => {
  await offset(seconds);
  await block();
  await offset(1);
  await block();
};
const now = async () => {
  const { lastRound } = await algorand.client.algod.status().do();
  return Number((await algorand.client.algod.block(lastRound).do()).block.header.timestamp);
};
await offset(1);

// ---------------------------------------------------------------- deployment
const work = fs.mkdtempSync(path.join(os.tmpdir(), 'xfn-algorand-'));
process.on('exit', () => fs.rmSync(work, { recursive: true }));
const records = path.join(work, 'deployments.json');
const deploy = async (...args) => {
  try {
    const { stdout } = await promisify(child.execFile)(process.execPath, [DEPLOY, ...args, '--records', records], {
      env: { PATH: process.env.PATH, ALGOD_TOKEN: token, DEPLOYER_MNEMONIC: algosdk.secretKeyToMnemonic(accounts.deployer.sk) },
    });
    return { ok: true, output: stdout };
  } catch (error) { return { ok: false, output: `${error.stdout}${error.stderr}` }; }
};
/** The check that anyone can run: it is given the records and the node, and no key. */
const verify = async (file = records) => {
  try {
    const { stdout } = await promisify(child.execFile)(process.execPath, [path.resolve(import.meta.dirname, '../deploy/verify.mjs'), 'local', '--records', file], {
      env: { PATH: process.env.PATH, ALGOD_TOKEN: token },
    });
    return { ok: true, output: stdout };
  } catch (error) { return { ok: false, output: `${error.stdout}${error.stderr}` }; }
};
const tokenArgs = ['token', 'local', '--admin', address.admin];
const plan = await deploy(...tokenArgs);
check('a plan sends nothing', plan.ok && plan.output.includes('Nothing was sent') && !fs.existsSync(records), plan.ok ? '' : plan.output);
const deployed = await deploy(...tokenArgs, '--broadcast');
check('the token deploys and passes its checks', deployed.ok, deployed.ok ? '' : deployed.output);
if (!deployed.ok) process.exit(1);
const { controller, asset } = JSON.parse(fs.readFileSync(records, 'utf8')).local.token;
// ARC-62: the application that knows the circulating supply is named in the metadata, whose hash the asset holds,
// and in a note on the transaction that created the asset.
const created = await algorand.client.algod.getAssetByID(BigInt(asset)).do();
check('the asset holds the hash of the metadata that names its controller', Buffer.from(created.params.metadataHash ?? []).toString('hex') === render(controller).hash);
const holds = (value, bytes, seen = new Set()) => {
  if (value instanceof Uint8Array) return bytes.equals(value);
  if (!value || typeof value !== 'object' || seen.has(value)) return false;
  seen.add(value);
  return (value instanceof Map ? [...value.values()] : Object.values(value)).some((inner) => holds(inner, bytes, seen));
};
let noted = false;
for (let { lastRound: round } = await algorand.client.algod.status().do(); round > 0n && !noted; round--) {
  noted = holds(await algorand.client.algod.block(round).do(), Buffer.from(`arc62:j{"application-id":${controller}}`));
}
check('the transaction that created the asset names the controller in its note', noted);

const [groupA, groupB] = ['a', 'b'].map(() => Array.from({ length: 16 }, () => Wallet.createRandom()));
const list = (wallets) => wallets.map((w) => w.address).join(',');
const bridged = await deploy('bridge', 'local', '--admin', address.admin, '--remote-chain', String(REMOTE),
  '--validators-a', list(groupA), '--quorum-a', '12', '--validators-b', list(groupB), '--quorum-b', '12', '--broadcast');
check('the bridge deploys with the largest groups and passes its checks', bridged.ok, bridged.ok ? '' : bridged.output);
if (!bridged.ok) process.exit(1);
const { application } = JSON.parse(fs.readFileSync(records, 'utf8')).local.bridge;
const xfn = new Xfn(algorand, { controller, bridge: application });
const [ctl, brg] = [xfn.controller, xfn.bridge];
const as = (who) => address[who];
const run = (app, method, who, ...args) => xfn.call(app, method, as(who), args);
const balance = async (who) => (await algorand.asset.getAccountInformation(who, BigInt(asset))).balance;
const supply = async () => (await ctl.send.call({ method: 'arc62_get_circulating_supply', args: [BigInt(asset)], sender: as('stranger'), suppressLog: true })).return;

// ---------------------------------------------------------------- token
await refused('genesis waits until the administrator has opted in', 'must optin', () => run(ctl, 'mint_genesis', 'stranger'));
for (const who of ['admin', 'alice', 'treasury']) await xfn.optIn(as(who));
const finished = await deploy(...tokenArgs, '--broadcast');
check('running the deployment again mints the genesis supply', finished.ok && await balance(as('admin')) === 10_000_000n * UNIT, finished.ok ? '' : finished.output);
const deployment = JSON.parse(fs.readFileSync(records, 'utf8')).local.token;
check('the records hold the three transactions and what was deployed', [deployment.controllerTransaction, deployment.assetTransaction, deployment.genesisTransaction].every((id) => /^[A-Z2-7]{52}$/.test(id))
  && /^[0-9a-f]{64}$/.test(deployment.controllerProgram) && deployment.metadataHash === render(controller).hash && deployment.genesisHash.length === 44);
const verified = await verify();
check('anyone can check the token against the repository, without a key', verified.ok && verified.output.includes('Circulating      10000000 XFN') && verified.output.includes('none appointed'), verified.ok ? '' : verified.output);
{
  const wrong = JSON.parse(fs.readFileSync(records, 'utf8'));
  wrong.local.token.admin = address.stranger;
  fs.writeFileSync(path.join(work, 'wrong.json'), JSON.stringify(wrong));
  const refusedCheck = await verify(path.join(work, 'wrong.json'));
  check('and it says so when the token is not what the records describe', !refusedCheck.ok && refusedCheck.output.includes('FAIL the administrator is the intended one'));
}
await refused('genesis is minted once', 'genesis already minted', () => run(ctl, 'mint_genesis', 'admin'));
await refused('XFN is created once', 'already created', () => run(ctl, 'create_token', 'admin'));
check('only the genesis supply circulates', await supply() === 10_000_000n * UNIT);
const send = (from, to, amount) => algorand.send.assetTransfer({ sender: as(from), receiver: as(to), assetId: BigInt(asset), amount, suppressLog: true });
await send('admin', 'alice', 1_000n * UNIT);
check('XFN moves in full', await balance(as('alice')) === 1_000n * UNIT);
for (const [method, onComplete] of [['update', algosdk.OnApplicationComplete.UpdateApplicationOC], ['delete', algosdk.OnApplicationComplete.DeleteApplicationOC]]) {
  for (const [name, app] of [['controller', ctl], ['bridge', brg]]) {
    const { byteCode } = JSON.parse(fs.readFileSync(new URL('../artifacts/Controller.arc56.json', import.meta.url), 'utf8'));
    await refused(`nobody can ${method} the ${name}`, 'logic eval error', () => (method === 'update'
      ? algorand.send.appUpdate({ sender: as('deployer'), appId: app.appId, approvalProgram: Buffer.from(byteCode.approval, 'base64'), clearStateProgram: Buffer.from(byteCode.clear, 'base64'), suppressLog: true })
      : algorand.send.appCall({ sender: as('deployer'), appId: app.appId, onComplete, suppressLog: true })));
  }
}

// ---------------------------------------------------------------- governance
const zero = algosdk.ALGORAND_ZERO_ADDRESS_STRING;
const strangers = [
  ['propose_admin', as('stranger')], ['propose_bridge_minter', BigInt(application)], ['propose_max_bridge_mint', 2_000_000n * UNIT], ['propose_chain', 5n, 1n],
  ['propose_bridge_fee', 1n],
  ['lower_max_bridge_mint', 1n], ['clear_bridge_minter'], ['set_bridge_fee', 1n, as('stranger')], ['set_pauser', as('stranger')], ['unpause'],
];
for (const [method, ...args] of strangers) await refused(`a stranger cannot call ${method}`, 'only the administrator', () => run(ctl, method, 'stranger', ...args));
for (const [method, ...args] of [['pause'], ['cancel', Buffer.from('max_bridge_mint')]]) await refused(`a stranger cannot call ${method}`, 'not authorized', () => run(ctl, method, 'stranger', ...args));
for (const [method, ...args] of [['propose_admin', as('stranger')], ['set_guardian', as('stranger')], ['recover_excess', as('stranger')],
  ['set_counterpart', randomBytes(32), randomBytes(32)], ['propose_validators', { group_a: group([groupA[0].address]), group_b: group([groupB[0].address]), quorum_a: 1n, quorum_b: 1n }]]) {
  await refused(`a stranger cannot call the bridge's ${method}`, 'only the administrator', () => run(brg, method, 'stranger', ...args));
}
await refused('the bridge starts once', 'already started', () => run(brg, 'start', 'deployer', { group_a: group([groupA[0].address]), group_b: group([groupB[0].address]), quorum_a: 1n, quorum_b: 1n }));
await refused('an EVM chain cannot have an assigned ID', 'invalid chain', () => run(ctl, 'propose_chain', 'admin', 2n ** 32n + 1n, 1n));
await refused('another chain cannot have an EIP-155 ID', 'invalid chain', () => run(ctl, 'propose_chain', 'admin', 5n, 2n));
await refused('this chain itself cannot be registered', 'invalid chain', () => run(ctl, 'propose_chain', 'admin', p.CHAIN_IDS.algorand.testnet, 2n));
await refused('the limit is not lowered by proposal', 'invalid proposal', () => run(ctl, 'propose_max_bridge_mint', 'admin', 1n));
await refused('the fee is at most 2%', 'fee too high', () => run(ctl, 'propose_bridge_fee', 'admin', 201n));
await refused('the fee is not raised at once', 'fee increase needs a proposal', () => run(ctl, 'set_bridge_fee', 'admin', 1n, as('treasury')));
await refused('a fee of nothing is not proposed', 'invalid proposal', () => run(ctl, 'propose_bridge_fee', 'admin', 0n));

const remote = { bridge: p.evmParty('0x1111111111111111111111111111111111111111'), token: p.evmParty('0xd608fF4B43348891217Aa03AF054D85f8e1BC464') };
await refused('the bridge cannot be paired with a chain that is not registered', 'invalid configuration', () => run(brg, 'set_counterpart', 'admin', getBytes(remote.bridge), getBytes(remote.token)));
await run(ctl, 'propose_chain', 'admin', REMOTE, 1n);
await run(ctl, 'propose_bridge_minter', 'admin', BigInt(application));
await run(ctl, 'propose_max_bridge_mint', 'admin', 2_000_000n * UNIT);
await run(ctl, 'cancel', 'admin', Buffer.from('max_bridge_mint'));
await refused('a cancelled proposal is gone', 'no such proposal', () => run(ctl, 'activate_max_bridge_mint', 'admin'));
await wait(2 * DAY - 60);
await refused('a proposal waits two days', 'proposal not ready', () => run(ctl, 'activate_bridge_minter', 'admin'));
await wait(120);
await run(ctl, 'activate_chain', 'stranger', REMOTE);
await run(ctl, 'activate_bridge_minter', 'stranger');
const withBridge = await verify();
check('the check knows the appointed bridge', withBridge.ok && withBridge.output.includes('ok   the appointed bridge runs the committed program')
  && withBridge.output.includes('ok   it is the bridge in the records'), withBridge.ok ? '' : withBridge.output);
await run(ctl, 'propose_max_bridge_mint', 'admin', 2_000_000n * UNIT);
await wait(9 * DAY + 60);
await refused('a proposal expires after nine days', 'proposal expired', () => run(ctl, 'activate_max_bridge_mint', 'admin'));
await refused('nothing can be locked before the bridge is paired', 'not paired', () => xfn.lock({
  sender: as('alice'), recipient: p.evmParty(Wallet.createRandom().address), amount: UNIT, hashlock: hexlify(randomBytes(32)), refundAfter: 2n ** 40n, burnBefore: 2n ** 41n,
}));
await refused('a remote address of the wrong shape is refused', 'invalid configuration', () => run(brg, 'set_counterpart', 'admin', randomBytes(32).fill(1), getBytes(remote.token)));
await run(brg, 'set_counterpart', 'admin', getBytes(remote.bridge), getBytes(remote.token));
await refused('the bridge is paired once', 'invalid configuration', () => run(brg, 'set_counterpart', 'admin', getBytes(remote.bridge), getBytes(remote.token)));
// A fee is announced two days ahead, so that no transfer on its way falls below its minimum. It is activated further down.
await run(ctl, 'propose_bridge_fee', 'admin', 100n);
await wait(2 * DAY + 60);
await refused('a fee needs a treasury', 'treasury required', () => run(ctl, 'activate_bridge_fee', 'stranger'));
await run(ctl, 'set_bridge_fee', 'admin', 0n, as('stranger'));
await refused('a treasury must have opted in', 'treasury has not opted in', () => run(ctl, 'activate_bridge_fee', 'stranger'));

// ---------------------------------------------------------------- Algorand to the other chain
const [quorumA, quorumB] = [groupA.slice(4), groupB.slice(0, 12)];
const receipt = () => ({ transactionReference: hexlify(randomBytes(32)), index: 7, blockNumber: 21_000_000, blockHash: hexlify(randomBytes(32)) });
const later = async (seconds = 3600) => BigInt(await now() + seconds);
const certify = async (stage, id, evidence, a, b, validUntil) => xfn.certify({ stage, id, evidence, a, b, validUntil: validUntil ?? await later() });
const relayer = as('relayer');
const wallet = p.evmParty(Wallet.createRandom().address);
const newLock = async (amount, more = {}) => {
  const preimage = hexlify(randomBytes(32));
  const result = await xfn.lock({
    sender: as('alice'), recipient: wallet, amount, hashlock: p.hashlockOf(preimage), refundAfter: await later(3600), burnBefore: await later(7200), ...more,
  });
  return { ...result, preimage };
};
await refused('a recipient of the wrong shape is refused', 'invalid recipient', () => newLock(UNIT, { recipient: hexlify(randomBytes(32)) }));
await refused('the other bridge is refused as recipient', 'invalid recipient', () => newLock(UNIT, { recipient: remote.bridge }));
await refused('a minimum above the amount is refused', 'invalid amount', () => newLock(UNIT, { minimumRecipientAmount: UNIT + 1n }));
await refused('an empty hashlock is refused', 'invalid hashlock', () => newLock(UNIT, { hashlock: toBeHex(0, 32) }));
await refused('a deadline in the past is refused', 'invalid deadline', () => newLock(UNIT, { refundAfter: 1n }));
const saved = STORAGE.lock;
STORAGE.lock = microAlgos(Number(saved.microAlgo) - 1);
await refused('the sender pays for the storage', 'payment too small', () => newLock(UNIT));
STORAGE.lock = saved;

const out = await newLock(100n * UNIT);
const locked = await xfn.deposit(out.id);
check('the lock has the protocol\'s transfer ID', p.transferId(locked.transfer) === out.id);
check('its fields can be read back from the ledger', locked.status === 1 && locked.transfer.depositor === partyOf(as('alice')) && addressOf(locked.transfer.depositor) === as('alice'));
const lockReceipt = await xfn.receipt(out.txIds.at(-1));
check('the receipt names a real transaction and block', /^0x[0-9a-f]{64}$/.test(lockReceipt.transactionReference) && lockReceipt.blockNumber > 0n && lockReceipt.blockHash !== toBeHex(0, 32));
await refused('a transfer is not refunded early', 'invalid deadline', () => xfn.refund({ sender: relayer, id: out.id }));

const registered = receipt();
const registryHash = p.receiptHash(registered);
const processing = async (certificateOf) => xfn.markProcessing({ sender: relayer, id: out.id, registryReceipt: registered, certificate: await certificateOf });
await refused('one signature too few is refused', 'invalid certificate', () => processing(certify('REGISTRY_FINALIZED', out.id, registryHash, quorumA.slice(1))));
await refused('one signature too many is refused', 'invalid certificate', () => processing(certify('REGISTRY_FINALIZED', out.id, registryHash, groupA.slice(0, 13))));
await refused('group B cannot sign for group A', 'invalid signature', () => processing(certify('REGISTRY_FINALIZED', out.id, registryHash, quorumB)));
await refused('a certificate for another step is refused', 'invalid signature', () => processing(certify('LOCK_FINALIZED', out.id, registryHash, quorumA)));
await refused('an expired certificate is refused', 'invalid certificate', () => processing(certify('REGISTRY_FINALIZED', out.id, registryHash, quorumA, [], 1_000n)));
{
  const { epoch, localChainId, bridge } = await xfn.route();
  const validUntil = await later();
  const digest = p.attestationDigest({ chainId: localChainId, bridge, stage: 'REGISTRY_FINALIZED', transferId: out.id, evidence: registryHash, epoch, validUntil });
  const signatures = p.signDigest(digest, quorumA);
  const twice = [signatures[0], ...signatures.slice(0, 11)];
  await refused('one signer does not count twice', 'invalid signature', () => processing(certificate({ epoch, validUntil, signaturesA: twice, signaturesB: [] })));
  await refused('unordered signatures are refused', 'invalid signature', () => processing(certificate({ epoch, validUntil, signaturesA: [...signatures].reverse(), signaturesB: [] })));
}
await refused('nothing burns before it is registered over there', 'invalid state', async () => xfn.burn({ sender: relayer, id: out.id, preimage: out.preimage, certificate: await certify('AUTHORIZE_BURN', out.id, registryHash, [], quorumB) }));
await processing(certify('REGISTRY_FINALIZED', out.id, registryHash, quorumA));
await wait(3700);
await refused('a transfer in progress is not refunded after the first deadline', 'invalid deadline', () => xfn.refund({ sender: relayer, id: out.id }));
const burn = async (more = {}) => xfn.burn({ sender: relayer, id: out.id, preimage: out.preimage, certificate: await certify('AUTHORIZE_BURN', out.id, registryHash, [], quorumB), ...more });
await refused('burning needs the sender\'s secret', 'invalid preimage', () => burn({ preimage: hexlify(randomBytes(32)) }));
await refused('burning needs group B', 'invalid certificate', async () => burn({ certificate: await certify('AUTHORIZE_BURN', out.id, registryHash, quorumA) }));
await burn();
check('the burn lowers the supply', await supply() === 9_999_900n * UNIT && (await xfn.deposit(out.id)).status === 3);
await refused('a transfer burns once', 'invalid state', () => burn());

const back = await newLock(50n * UNIT);
await wait(3700);
await xfn.refund({ sender: relayer, id: back.id });
check('a transfer nobody took up is refunded in full', await balance(as('alice')) === 900n * UNIT);
await refused('it is refunded once', 'invalid state', () => xfn.refund({ sender: relayer, id: back.id }));
const stuck = await newLock(50n * UNIT);
await xfn.markProcessing({ sender: relayer, id: stuck.id, registryReceipt: registered, certificate: await certify('REGISTRY_FINALIZED', stuck.id, registryHash, quorumA) });
await wait(7300);
await refused('nothing burns after the last deadline', 'invalid deadline', async () => xfn.burn({ sender: relayer, id: stuck.id, preimage: stuck.preimage, certificate: await certify('AUTHORIZE_BURN', stuck.id, registryHash, [], quorumB) }));
await xfn.refund({ sender: relayer, id: stuck.id });
check('a transfer that was never burned is refunded in full', await balance(as('alice')) === 900n * UNIT);

// ---------------------------------------------------------------- the other chain to Algorand
const route = await xfn.route();
let nonce = 2n ** 200n; // some chains use more than 64 bits
const incoming = async (amount, more = {}) => ({
  sourceChainId: REMOTE, sourceBridge: remote.bridge, sourceToken: remote.token, destinationChainId: route.localChainId, destinationBridge: route.bridge,
  destinationToken: route.token, nonce: nonce++, depositor: wallet, recipient: partyOf(as('bob')), amount, minimumRecipientAmount: 0n,
  hashlock: hexlify(randomBytes(32)), refundAfter: await later(3600), burnBefore: await later(7200), ...more,
});
const register = async (transfer, signers = quorumA) => {
  const lockReceiptThere = receipt();
  return xfn.register({ sender: relayer, transfer, lockReceipt: lockReceiptThere, certificate: await certify('LOCK_FINALIZED', p.transferId(transfer), p.receiptHash(lockReceiptThere), signers) });
};
const mint = async (id, { burnReceipt = receipt(), supplyAfterBurn = 5n * UNIT, a = quorumA, b = quorumB } = {}) => xfn.mint({
  sender: relayer, id, burnReceipt, supplyAfterBurn, certificate: await certify('BURN_FINALIZED', id, p.evidenceHash(burnReceipt, supplyAfterBurn), a, b),
});
const first = await incoming(250n * UNIT);
await refused('a recipient who has not opted in is refused before anything burns', 'recipient has not opted in', () => register(first));
await xfn.optIn(as('bob'));
await refused('the bridge is refused as recipient', 'invalid transfer', async () => register(await incoming(UNIT, { recipient: route.bridge })));
await refused('a depositor of the wrong shape is refused', 'invalid transfer', async () => register(await incoming(UNIT, { depositor: hexlify(randomBytes(32)) })));
await refused('more than the cap leaves is refused', 'cap exceeded', async () => register(await incoming(2_000_000_000n * UNIT)));
await refused('an amount above the cap is refused', 'invalid transfer', async () => register(await incoming(2_000_000_001n * UNIT)));
await refused('a late registration is refused', 'invalid deadline', async () => register(await incoming(UNIT, { refundAfter: 5n })));
const { id } = await register(first);
check('the registration has the protocol\'s transfer ID', id === p.transferId(first));
await refused('a transfer is registered once', 'invalid state', () => register(first));
await refused('minting needs group B', 'invalid certificate', () => mint(id, { b: [] }));
await refused('minting needs group A', 'invalid certificate', () => mint(id, { a: [] }));
await refused('a transfer that is not registered is not minted', 'invalid state', () => mint(hexlify(randomBytes(32))));
const burnReceipt = receipt();
await run(ctl, 'set_pauser', 'admin', as('pauser'));
await run(ctl, 'pause', 'pauser');
await refused('nothing is minted while paused', 'bridge paused', () => mint(id, { burnReceipt }));
await refused('the pauser cannot resume', 'only the administrator', () => run(ctl, 'unpause', 'pauser'));
await run(ctl, 'unpause', 'admin');
const minted = await mint(id, { burnReceipt });
const fee = minted.transactions.at(-1).fee;
check('24 signatures of 32 validators mint the amount', await balance(as('bob')) === 250n * UNIT, `fee ${Number(fee) / 1e6} ALGO`);
check('the supply is right again', await supply() === 10_000_150n * UNIT);
await refused('a transfer is minted once', 'invalid state', () => mint(id, { burnReceipt }));
const copy = await register(await incoming(UNIT));
await refused('one burn is minted once', 'source burn already minted', () => mint(copy.id, { burnReceipt }));

await run(ctl, 'set_bridge_fee', 'admin', 0n, as('treasury'));
await run(ctl, 'activate_bridge_fee', 'stranger');
await mint(copy.id);
check('the bridge fee goes to the treasury', await balance(as('treasury')) === UNIT / 100n && await balance(as('bob')) === 250n * UNIT + UNIT * 99n / 100n);
const strict = await register(await incoming(UNIT, { minimumRecipientAmount: UNIT }));
await refused('the recipient gets at least the minimum', 'minimum not met', () => mint(strict.id));
await run(ctl, 'propose_bridge_fee', 'admin', 200n);
await run(ctl, 'set_bridge_fee', 'admin', 0n, zero);
await refused('lowering the fee withdraws a waiting raise', 'no such proposal', () => run(ctl, 'activate_bridge_fee', 'admin'));
await mint(strict.id);
const large = await register(await incoming(1_000_001n * UNIT));
await refused('one mint cannot exceed the limit', 'amount above limit', () => mint(large.id));
await run(ctl, 'propose_max_bridge_mint', 'admin', 3_000_000n * UNIT);
await run(ctl, 'lower_max_bridge_mint', 'admin', UNIT);
await refused('lowering the limit withdraws a waiting raise', 'no such proposal', () => run(ctl, 'activate_max_bridge_mint', 'admin'));
const lower = await register(await incoming(2n * UNIT));
await refused('a lowered limit counts at once', 'amount above limit', () => mint(lower.id));
const cancel = async () => {
  const refundReceipt = receipt();
  return xfn.cancelRegistration({ sender: relayer, id: lower.id, refundReceipt, certificate: await certify('REFUND_FINALIZED', lower.id, p.receiptHash(refundReceipt), quorumA, quorumB) });
};
await refused('a registration is not cancelled while the source can still burn', 'invalid deadline', cancel);
await wait(7300);
await cancel();
await refused('a cancelled registration is not minted', 'invalid state', () => mint(lower.id));

await refused('nobody but the bridge can mint', 'only the bridge', async () => {
  const payment = await algorand.createTransaction.payment({ sender: as('admin'), receiver: ctl.appAddress, amount: STORAGE.mint });
  return run(ctl, 'mint_for_bridge', 'admin', payment, randomBytes(32), REMOTE, randomBytes(32), 0n, as('admin'), UNIT, 0n);
});
await refused('nobody but the bridge can burn for it', 'only the bridge', async () => {
  const tokens = await algorand.createTransaction.assetTransfer({ sender: as('admin'), receiver: ctl.appAddress, assetId: BigInt(asset), amount: UNIT });
  return run(ctl, 'burn_for_bridge', 'admin', tokens, randomBytes(32), REMOTE);
});

// ---------------------------------------------------------------- rotation, handover, recovery
const validators = (a, b, quorum_a = 1n, quorum_b = 1n) => ({ group_a: a, group_b: b, quorum_a, quorum_b });
const [oneA, oneB] = [group([groupA[0].address]), group([groupB[0].address])];
await refused('a validator cannot be in both groups', 'invalid group', () => run(brg, 'propose_validators', 'admin', validators(oneA, oneA)));
await refused('a validator cannot be listed twice', 'invalid group', () => run(brg, 'propose_validators', 'admin', validators(Buffer.concat([oneA, oneA]), oneB)));
await refused('the zero address is no validator', 'invalid group', () => run(brg, 'propose_validators', 'admin', validators(Buffer.alloc(20), oneB)));
await refused('a quorum larger than its group is refused', 'invalid group', () => run(brg, 'propose_validators', 'admin', validators(oneA, oneB, 2n)));
await refused('a quorum of nobody is refused', 'invalid quorum', () => run(brg, 'propose_validators', 'admin', validators(oneA, oneB, 0n)));
const pendingLock = await newLock(10n * UNIT);
const old = await certify('REGISTRY_FINALIZED', pendingLock.id, registryHash, quorumA, [], await later(5 * DAY));
await run(brg, 'propose_validators', 'admin', validators(group(groupA.map((w) => w.address)), oneB));
await run(brg, 'propose_validators', 'admin', validators(oneA, oneB));
await refused('new validators wait two days', 'proposal not ready', () => run(brg, 'activate_validators', 'admin'));
await wait(2 * DAY + 60);
await run(brg, 'activate_validators', 'stranger');
const recent = await newLock(5n * UNIT);
await refused('certificates of the old validators stop working', 'invalid certificate', () => xfn.markProcessing({ sender: relayer, id: recent.id, registryReceipt: registered, certificate: old }));
await xfn.markProcessing({ sender: relayer, id: recent.id, registryReceipt: registered, certificate: await certify('REGISTRY_FINALIZED', recent.id, registryHash, [groupA[0]]) });
check('the new validators can sign', (await xfn.deposit(recent.id)).status === 2);

await send('alice', 'bob', UNIT);
await algorand.send.assetTransfer({ sender: as('alice'), receiver: brg.appAddress, assetId: BigInt(asset), amount: 3n * UNIT, suppressLog: true });
const beforeRecovery = await balance(as('admin'));
await run(brg, 'recover_excess', 'admin', as('admin'));
check('only XFN sent by mistake can be recovered, not what is locked', await balance(as('admin')) - beforeRecovery === 3n * UNIT && await balance(brg.appAddress) === 15n * UNIT);
await refused('then there is nothing left to recover', 'invalid amount', () => run(brg, 'recover_excess', 'admin', as('admin')));

await run(ctl, 'propose_admin', 'admin', as('admin2'));
await run(ctl, 'propose_max_bridge_mint', 'admin', 500n * UNIT);
await refused('the pauser cannot withdraw a handover', 'only the administrator', () => run(ctl, 'cancel', 'pauser', Buffer.from('admin')));
await run(ctl, 'cancel', 'pauser', Buffer.from('max_bridge_mint'));
await run(ctl, 'propose_max_bridge_mint', 'admin', 500n * UNIT);
await run(brg, 'propose_admin', 'admin', as('admin2'));
await run(brg, 'propose_validators', 'admin', validators(oneA, oneB));
await wait(2 * DAY + 60);
await refused('only the new administrator can accept', 'only the new administrator', () => run(ctl, 'activate_admin', 'admin'));
await run(ctl, 'activate_admin', 'admin2');
await run(brg, 'activate_admin', 'admin2');
await refused('the old administrator has no power left', 'only the administrator', () => run(ctl, 'set_pauser', 'admin', as('admin')));
await refused('nor do the changes it announced', 'no such proposal', () => run(ctl, 'activate_max_bridge_mint', 'admin2'));
await refused('nor the validators it announced', 'no such proposal', () => run(brg, 'activate_validators', 'admin2'));

// ---------------------------------------------------------------- a replaced bridge
// The limit for one mint is 1 XFN by now, and the first bridge has one validator in each group.
const firstOnes = { a: [groupA[0]], b: [groupB[0]] };
const secondOnes = { a: [groupA[1]], b: [groupB[1]] };
/** A client that sends what its own check would refuse, so that the bridge has to. */
const unchecked = (bridge) => Object.assign(new Xfn(algorand, { controller, bridge }), { checkInherited: async () => {} });
const onItsWay = await incoming(UNIT);
const { id: onItsWayId } = await register(onItsWay, firstOnes.a);
const arrived = await incoming(UNIT);
await mint((await register(arrived, firstOnes.a)).id, firstOnes);

// As the README says: the first bridge's record is renamed, and the script then creates one that replaces it.
const renamed = JSON.parse(fs.readFileSync(records, 'utf8'));
renamed.local.previousBridge = renamed.local.bridge;
delete renamed.local.bridge;
fs.writeFileSync(records, JSON.stringify(renamed));
const replacement = await deploy('bridge', 'local', '--admin', address.admin2, '--remote-chain', String(REMOTE),
  '--validators-a', groupA[1].address, '--quorum-a', '1', '--validators-b', groupB[1].address, '--quorum-b', '1', '--broadcast');
check('a bridge that replaces the first one deploys and passes its checks', replacement.ok && replacement.output.includes(`${route.bridge}, and mints`), replacement.ok ? '' : replacement.output);
if (!replacement.ok) process.exit(1);
const second = JSON.parse(fs.readFileSync(records, 'utf8')).local.bridge.application;
const xfn2 = new Xfn(algorand, { controller, bridge: second });
const brg2 = xfn2.bridge;
const remote2 = p.evmParty('0x2222222222222222222222222222222222222222');
/** `on` is the bridge that is asked, and `by` the bridge whose validators' certificate it is given. */
const inherit = async (transfer, { burnReceipt = receipt(), supplyAfterBurn = 5n * UNIT, a = secondOnes.a, b = secondOnes.b, on = xfn2, by = on, signed } = {}) => on.mintInherited({
  sender: relayer, transfer, burnReceipt, supplyAfterBurn,
  certificate: signed ?? await by.certify({ stage: 'BURN_FINALIZED', id: p.transferId(transfer), evidence: p.evidenceHash(burnReceipt, supplyAfterBurn), a, b, validUntil: await later() }),
});
await refused('a bridge that replaces none inherits nothing', 'no predecessor', () => inherit(onItsWay, { ...firstOnes, on: unchecked(application) }));
await refused('the client says so before anything is sent', 'replaces no other bridge', () => inherit(onItsWay, { ...firstOnes, on: xfn }));
await refused('an unpaired bridge inherits nothing', 'not paired', () => inherit(onItsWay, { on: unchecked(second) }));
await run(brg2, 'set_counterpart', 'admin2', getBytes(remote2), getBytes(remote.token));
const route2 = await xfn2.route();
check('the new bridge knows the bridge it replaces and what that one was paired with', route2.predecessor === route.bridge && route2.predecessorCounterpart === remote.bridge && route.predecessor === null);
await refused('a bridge that is not appointed yet inherits nothing', 'only the bridge', () => inherit(onItsWay));
for (const [label, parties] of [['a predecessor without its counterpart', [route.bridge, toBeHex(0, 32)]], ['a counterpart without a predecessor', [toBeHex(0, 32), remote.bridge]]]) {
  await refused(`a bridge is not created with ${label}`, 'assert failed', () => create(algorand, as('deployer'), BRIDGE, [as('admin2'), BigInt(controller), REMOTE, ...parties.map((party) => getBytes(party))]));
}

await run(ctl, 'propose_bridge_minter', 'admin2', brg2.appId);
await wait(2 * DAY + 60);
await run(ctl, 'activate_bridge_minter', 'stranger');
await refused('a bridge that was replaced cannot mint', 'only the bridge', () => mint(onItsWayId, firstOnes));

// Each of these is attested by both groups of the new bridge. Only the route stands in the way: the bridge fills in
// the one it inherits, so what was signed is another transfer.
const raw = unchecked(second);
for (const [label, change] of [
  ['addressed to the new bridge itself', { sourceBridge: remote2, destinationBridge: route2.bridge }],
  ['from the new bridge\'s own counterpart', { sourceBridge: remote2 }],
  ['addressed to any other bridge', { destinationBridge: hexlify(randomBytes(32)) }],
  ['of another token', { sourceToken: p.evmParty(Wallet.createRandom().address) }],
  ['from another chain', { sourceChainId: 10n }],
]) {
  await refused(`a transfer ${label} is not inherited`, 'invalid signature', () => inherit({ ...onItsWay, ...change }, { on: raw }));
}
await refused('the client refuses such a transfer with a reason', 'not on its way', () => inherit({ ...onItsWay, destinationBridge: route2.bridge }));
await refused('the new bridge is refused as recipient', 'invalid transfer', () => inherit({ ...onItsWay, recipient: route2.bridge }));
await refused('inheriting needs group A of the new bridge', 'invalid certificate', () => inherit(onItsWay, { a: [] }));
await refused('and its group B', 'invalid certificate', () => inherit(onItsWay, { b: [] }));
await refused('the old bridge\'s validators cannot sign for the new one', 'invalid signature', () => inherit(onItsWay, firstOnes));
{
  // What the new bridge's validators signed for the old bridge does not count at the new one.
  const [evidenceReceipt, validUntil] = [receipt(), await later()];
  const digest = p.attestationDigest({
    chainId: route2.localChainId, bridge: route.bridge, stage: 'BURN_FINALIZED', transferId: onItsWayId, evidence: p.evidenceHash(evidenceReceipt, 5n * UNIT), epoch: route2.epoch, validUntil,
  });
  const signed = certificate({ epoch: route2.epoch, validUntil, signaturesA: p.signDigest(digest, secondOnes.a), signaturesB: p.signDigest(digest, secondOnes.b) });
  await refused('a certificate for the old bridge is not one for the new', 'invalid signature', () => inherit(onItsWay, { burnReceipt: evidenceReceipt, signed }));
}
await run(ctl, 'pause', 'pauser');
await refused('nothing is inherited while paused', 'bridge paused', () => inherit(onItsWay));
await run(ctl, 'unpause', 'admin2');
await refused('the limit for one mint holds for inherited transfers', 'amount above limit', async () => inherit(await incoming(2n * UNIT)));

const bobBefore = await balance(as('bob'));
const inheritedBurn = receipt();
await inherit(onItsWay, { burnReceipt: inheritedBurn });
const totals = await brg2.state.global.getAll();
check('the new bridge mints what was burned for the old one', await balance(as('bob')) - bobBefore === UNIT && BigInt(totals.total_inherited) === UNIT && BigInt(totals.total_minted) === 0n);
await refused('an inherited transfer is minted once', 'transfer already minted', () => inherit(onItsWay));
await refused('what the old bridge minted is not inherited', 'transfer already minted', () => inherit(arrived));
await refused('one burn is inherited once', 'source burn already minted', async () => inherit(await incoming(UNIT), { burnReceipt: inheritedBurn }));

const own = await incoming(UNIT, { sourceBridge: remote2, destinationBridge: route2.bridge });
const [ownLock, ownBurn] = [receipt(), receipt()];
const ownId = p.transferId(own);
const certify2 = async (stage, evidence, a, b) => xfn2.certify({ stage, id: ownId, evidence, a, b, validUntil: await later() });
await xfn2.register({ sender: relayer, transfer: own, lockReceipt: ownLock, certificate: await certify2('LOCK_FINALIZED', p.receiptHash(ownLock), secondOnes.a) });
await xfn2.mint({ sender: relayer, id: ownId, burnReceipt: ownBurn, supplyAfterBurn: 5n * UNIT, certificate: await certify2('BURN_FINALIZED', p.evidenceHash(ownBurn, 5n * UNIT), secondOnes.a, secondOnes.b) });
check('the new bridge mints its own transfers as usual', await balance(as('bob')) - bobBefore === 2n * UNIT);

const stranded = await newLock(2n * UNIT);
await xfn.markProcessing({ sender: relayer, id: stranded.id, registryReceipt: registered, certificate: await certify('REGISTRY_FINALIZED', stranded.id, registryHash, firstOnes.a) });
await refused('a bridge that was replaced cannot burn', 'only the bridge', async () => xfn.burn({
  sender: relayer, id: stranded.id, preimage: stranded.preimage, certificate: await certify('AUTHORIZE_BURN', stranded.id, registryHash, [], firstOnes.b),
}));
await wait(7300);
const aliceBefore = await balance(as('alice'));
await xfn.refund({ sender: relayer, id: stranded.id });
check('what is locked in it is refunded after its deadline', await balance(as('alice')) - aliceBefore === 2n * UNIT);

await run(ctl, 'propose_bridge_minter', 'admin2', BigInt(application));
await run(ctl, 'clear_bridge_minter', 'admin2');
await refused('removing the bridge withdraws a waiting proposal for another', 'no such proposal', () => run(ctl, 'activate_bridge_minter', 'admin2'));
const last = await register(await incoming(UNIT), [groupA[0]]);
await refused('a bridge that was removed cannot mint', 'only the bridge', () => mint(last.id, { a: [groupA[0]], b: [groupB[0]] }));
await xfn.refund({ sender: relayer, id: pendingLock.id });

const holders = await Promise.all(['admin', 'alice', 'bob', 'treasury'].map((n) => balance(as(n))));
check('all XFN is accounted for', holders.reduce((sum, v) => sum + v, 0n) + await balance(brg.appAddress) + await balance(brg2.appAddress) === await supply(), `${await supply() / UNIT} XFN`);

// ---------------------------------------------------------------- what the bridges refuse besides
const none = toBeHex(0, 32);
const storage = (who, amount, receiver = brg.appAddress) => algorand.createTransaction.payment({ sender: as(who), receiver, amount, note: `${Date.now()} ${Math.random()}` });
const tokensOf = (who, receiver, assetId = BigInt(asset), amount = UNIT) => algorand.createTransaction.assetTransfer({ sender: as(who), receiver, assetId, amount, note: `${Date.now()} ${Math.random()}` });
const rawLock = async (payment, tokens) => run(brg, 'lock', 'alice', await payment, await tokens, getBytes(wallet), 0n, randomBytes(32), await later(3600), await later(7200));
await refused('XFN that is not sent to the bridge is not locked', 'not sent here', () => rawLock(storage('alice', STORAGE.lock), tokensOf('alice', as('alice'))));
await refused('nobody locks another account\'s XFN', 'not the sender\'s own XFN', () => rawLock(storage('alice', STORAGE.lock), tokensOf('bob', brg.appAddress)));
await refused('the storage payment must go to the bridge', 'invalid payment', () => rawLock(storage('alice', STORAGE.lock, as('alice')), tokensOf('alice', brg.appAddress)));
for (const [label, change] of [['without its transaction', { transactionReference: none }], ['without its block', { blockHash: none }], ['without a block number', { blockNumber: 0 }]]) {
  await refused(`a receipt ${label} is refused`, 'invalid receipt', async () => {
    const [transfer, lockReceiptThere] = [await incoming(UNIT), { ...receipt(), ...change }];
    return xfn.register({ sender: relayer, transfer, lockReceipt: lockReceiptThere, certificate: await certify('LOCK_FINALIZED', p.transferId(transfer), p.receiptHash(lockReceiptThere), [groupA[0]]) });
  });
}
await refused('the payment for a mint must go to the bridge', 'invalid payment', async () => {
  const [burnReceiptThere, supplyAfterBurn] = [receipt(), 5n * UNIT];
  const args = [await storage('relayer', STORAGE.mint, relayer), getBytes(last.id),
    { transaction_reference: getBytes(burnReceiptThere.transactionReference), index: 7n, block_number: 21_000_000n, block_hash: getBytes(burnReceiptThere.blockHash) },
    supplyAfterBurn, await certify('BURN_FINALIZED', last.id, p.evidenceHash(burnReceiptThere, supplyAfterBurn), [groupA[0]], [groupB[0]])];
  return algorand.newGroup()
    .addAppCallMethodCall(await brg.params.call({ method: 'party', sender: relayer, args: [], maxFee: microAlgos(1_000) }))
    .addAppCallMethodCall(await brg.params.call({ method: 'mint', sender: relayer, args, maxFee: microAlgos(200_000) }))
    .send({ coverAppCallInnerTransactionFees: true, populateAppCallResources: true, suppressLog: true });
});
const unstarted = new Xfn(algorand, { controller, bridge: await create(algorand, as('deployer'), BRIDGE, [as('admin2'), BigInt(controller), REMOTE, getBytes(none), getBytes(none)]) });
await refused('only its deployer starts a bridge', 'only the deployer', () => unstarted.call(unstarted.bridge, 'start', as('stranger'), [validators(oneA, oneB)]));
await refused('with no proposal there is nothing to withdraw', 'no such proposal', () => run(brg2, 'cancel_proposals', 'admin2'));
await run(brg2, 'set_guardian', 'admin2', as('pauser'));
await run(brg2, 'propose_validators', 'admin2', validators(oneA, oneB));
await refused('a stranger cannot withdraw the bridge\'s proposals', 'not authorized', () => run(brg2, 'cancel_proposals', 'stranger'));
await run(brg2, 'cancel_proposals', 'pauser');
await refused('the guardian withdraws what is waiting', 'no such proposal', () => run(brg2, 'activate_validators', 'admin2'));
await run(brg2, 'propose_admin', 'admin2', as('admin'));
await run(brg2, 'cancel_proposals', 'admin2');
await refused('and so does the administrator', 'no such proposal', () => run(brg2, 'activate_admin', 'admin'));

// ---------------------------------------------------------------- what the controller refuses besides
// A second controller, with an XFN of its own, so that none of this touches the first. Alice administers it.
const MAX = 2_000_000_000n * UNIT;
// No client knows an application before it exists, so these two are told apart by the check that failed, not its text.
await refused('a controller needs an administrator', 'global ZeroAddress; !=; assert', () => create(algorand, as('deployer'), CONTROLLER, [zero, 0n]));
await refused('its genesis supply cannot exceed the cap', `// ${MAX}; <=; assert`, () => create(algorand, as('deployer'), CONTROLLER, [as('alice'), MAX + 1n]));
const controller2 = await create(algorand, as('deployer'), CONTROLLER, [as('alice'), 0n]);
const xfnB = new Xfn(algorand, { controller: controller2 });
const ctl2 = xfnB.controller;
const here2 = ctl2.appAddress.toString();
await algorand.send.payment({ sender: as('deployer'), receiver: here2, amount: algo(2), suppressLog: true });
await xfnB.call(ctl2, 'create_token', as('stranger'));
const asset2 = await xfnB.asset();
const run2 = (method, who, ...args) => xfnB.call(ctl2, method, as(who), args);
const view2 = async (method, ...args) => (await ctl2.send.call({ method, args, sender: as('stranger'), populateAppCallResources: true, suppressLog: true })).return;
const state2 = () => ctl2.state.global.getAll();
const balance2 = async (who) => (await algorand.asset.getAccountInformation(who, asset2)).balance;

check('anyone can create the asset, and the controller names it', asset2 > 0n && await view2('token') === asset2);
await refused('the controller answers for its own asset only', 'not XFN', () => view2('arc62_get_circulating_supply', BigInt(asset)));
check('nothing circulates of an asset that does not exist', await view2('arc62_get_circulating_supply', 4_000_000_000n) === 0n);
check('a chain that is not registered has no type', await view2('chain_type', REMOTE) === 0n);
await refused('a genesis supply of nothing is never minted', 'genesis already minted', () => run2('mint_genesis', 'stranger'));
await refused('the administrator cannot hand over to itself', 'invalid proposal', () => run2('propose_admin', 'alice', as('alice')));
await refused('nor to nobody', 'invalid proposal', () => run2('propose_admin', 'alice', zero));
await refused('the controller cannot be its own bridge', 'invalid proposal', () => run2('propose_bridge_minter', 'alice', controller2));
await refused('the limit cannot be raised above the cap', 'invalid proposal', () => run2('propose_max_bridge_mint', 'alice', MAX + 1n));
await refused('a chain needs an ID', 'invalid chain', () => run2('propose_chain', 'alice', 0n, 1n));
await refused('a chain needs a type', 'invalid chain', () => run2('propose_chain', 'alice', 5n, 0n));
await refused('and one that is known', 'invalid chain', () => run2('propose_chain', 'alice', 5n, 4n));
await refused('the limit cannot be lowered to nothing', 'invalid amount', () => run2('lower_max_bridge_mint', 'alice', 0n));
await refused('lowering needs a lower limit', 'invalid amount', () => run2('lower_max_bridge_mint', 'alice', 1_000_000n * UNIT));
await run2('lower_max_bridge_mint', 'alice', 1_000n);
await run2('propose_max_bridge_mint', 'alice', 2_000n);
const again = await run2('propose_max_bridge_mint', 'alice', 3_000n);
check('a proposal that replaces another reports that one as withdrawn', again.confirmation.logs.length === 2);
await run2('cancel', 'alice', Buffer.from('max_bridge_mint'));
check('the limit is lowered at once, with no proposal to withdraw', BigInt((await state2()).max_bridge_mint) === 1_000n);
await refused('with no bridge there is none to remove', 'no bridge minter', () => run2('clear_bridge_minter', 'alice'));
await refused('the controller cannot be the treasury', 'invalid recipient', () => run2('set_bridge_fee', 'alice', 0n, here2));
await refused('with no proposal there is nothing to cancel', 'no such proposal', () => run2('cancel', 'alice', Buffer.from('bridge_minter')));
await run2('propose_admin', 'alice', as('bob'));
await run2('cancel', 'alice', Buffer.from('admin'));
await refused('the administrator can withdraw a handover', 'no such proposal', () => run2('activate_admin', 'bob'));

// An application that calls the controller with whatever it is told to. See probe/probe.py.
const PROBE = fs.readFileSync(new URL('./probe/Probe.arc56.json', import.meta.url), 'utf8');
const probeId = await create(algorand, as('deployer'), PROBE, []);
const probe = new AppClient({ appId: probeId, appSpec: PROBE, algorand });
const probeAddress = probe.appAddress.toString();
await algorand.send.payment({ sender: as('deployer'), receiver: probeAddress, amount: algo(5), suppressLog: true });
const asProbe = (method, ...args) => xfnB.call(probe, method, relayer, args);
for (const id of [asset2, BigInt(asset)]) await asProbe('opt_in', id);

const controller3 = await create(algorand, as('deployer'), CONTROLLER, [probeAddress, 0n]);
// A client for it, so that its reason for refusing can be read.
const xfnC = new Xfn(algorand, { controller: controller3 });
check('an application can administer a controller', (await xfnC.controller.state.global.getAll()).admin === probeAddress);
await refused('an administrator that is an application cannot be the bridge too', 'invalid proposal', () => asProbe('propose_bridge_minter', controller3, probeId));

await run2('propose_chain', 'alice', REMOTE, 1n);
await run2('propose_bridge_minter', 'alice', probeId);
await run2('propose_admin', 'alice', probeAddress);
await run2('set_bridge_fee', 'alice', 0n, as('alice'));
await run2('propose_bridge_fee', 'alice', 100n);
await wait(2 * DAY + 60);
await run2('activate_chain', 'stranger', REMOTE);
await run2('activate_bridge_minter', 'stranger');
check('a registered chain has its type', await view2('chain_type', REMOTE) === 1n);
await refused('a chain is registered once', 'chain already registered', () => run2('propose_chain', 'alice', REMOTE, 1n));
await refused('the appointed bridge is not proposed again', 'invalid proposal', () => run2('propose_bridge_minter', 'alice', probeId));
await refused('the bridge cannot be proposed as administrator', 'invalid proposal', () => run2('propose_admin', 'alice', probeAddress));
await refused('nor accept a handover that was proposed before it was appointed', 'invalid proposal', () => asProbe('activate_admin', controller2));

// The appointed bridge itself, sending what the real one never would.
const mintAs = ({ payTo = here2, pay = STORAGE.mint.microAlgo, id = randomBytes(32), chain = REMOTE, reference = randomBytes(32), to = probeAddress, amount = 5n } = {}) => asProbe(
  'mint', controller2, payTo, pay, id, chain, reference, 0n, to, amount, 0n,
);
await refused('the bridge cannot mint nothing', 'invalid amount', () => mintAs({ amount: 0n }));
await refused('nor to the controller, where XFN counts as not minted', 'invalid recipient', () => mintAs({ to: here2 }));
await refused('nor without a transfer ID', 'invalid evidence', () => mintAs({ id: getBytes(none) }));
await refused('nor without the source burn', 'invalid evidence', () => mintAs({ reference: getBytes(none) }));
await refused('nor from a chain that is not registered', 'chain not registered', () => mintAs({ chain: 99n }));
await refused('nor while paying someone else for the records', 'invalid payment', () => mintAs({ payTo: probeAddress }));
await refused('nor without paying for them', 'payment too small', () => mintAs({ pay: 0n }));
await mintAs();
check('what it sends rightly is minted', await balance2(probeAddress) === 5n);
await algorand.send.assetOptIn({ sender: as('alice'), assetId: asset2, suppressLog: true });
await refused('another asset is not locked in a bridge', 'not XFN', () => rawLock(storage('alice', STORAGE.lock), tokensOf('alice', as('alice'), asset2, 0n)));
await run2('activate_bridge_fee', 'stranger');
await mintAs({ to: as('alice'), amount: 1_000n });
check('the treasury pays no fee on what is minted to it', await balance2(as('alice')) === 1_000n);
await mintAs({ amount: 1_000n });
check('everyone else does', await balance2(probeAddress) === 995n && await balance2(as('alice')) === 1_010n);

const burnAs = ({ assetId = asset2, to = here2, amount = 1n, closeTo = zero, id = randomBytes(32), chain = REMOTE } = {}) => asProbe('burn', controller2, assetId, to, amount, closeTo, id, chain);
await refused('the bridge cannot burn without a transfer ID', 'invalid evidence', () => burnAs({ id: getBytes(none) }));
await refused('nor another asset', 'not XFN', () => burnAs({ assetId: BigInt(asset), to: probeAddress, amount: 0n }));
await refused('nor XFN that it sends elsewhere', 'not sent here', () => burnAs({ to: probeAddress }));
await refused('nor nothing', 'invalid amount', () => burnAs({ amount: 0n }));
await refused('nor for a chain that is not registered', 'chain not registered', () => burnAs({ chain: 99n }));
await refused('nor while closing out, which would send more than it reports', 'invalid tokens', () => burnAs({ closeTo: as('alice') }));
const burned = await burnAs();
check('what it burns rightly leaves the supply', burned.return === 2_004n && await view2('arc62_get_circulating_supply', asset2) === 2_004n);

// A bridge whose programs are replaced after it was checked and appointed is no longer the bridge.
const replaceProbe = (clear) => algorand.send.appUpdate({
  sender: as('stranger'), appId: probeId, approvalProgram: Buffer.from(JSON.parse(PROBE).byteCode.approval, 'base64'), clearStateProgram: Uint8Array.from([11, 0x81, clear]), suppressLog: true,
});
await replaceProbe(2);
await refused('a bridge that was changed cannot mint', 'bridge was changed', () => mintAs());
await refused('nor burn', 'bridge was changed', () => burnAs());
await run2('clear_bridge_minter', 'alice');
await run2('propose_bridge_minter', 'alice', probeId);
await replaceProbe(3);

await run2('propose_admin', 'alice', as('bob'));
await wait(2 * DAY + 60);
await refused('a bridge that was changed while it waited is not appointed', 'bridge was changed', () => run2('activate_bridge_minter', 'stranger'));
await run2('activate_admin', 'bob');
const handed = await state2();
check('an administrator who was also the pauser hands over both', handed.admin === as('bob') && handed.pauser === as('bob'));

console.log(failures ? `\n${failures} checks failed` : '\nall checks passed');
process.exitCode = failures ? 1 : 0;
