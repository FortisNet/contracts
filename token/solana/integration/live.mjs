// Deploys XFN and its bridge to a Solana validator with ../deploy/deploy.mjs, and moves XFN both ways.
//
// ../test covers the programs' rules inside the runtime alone. This adds what only a network has: the deployment, the
// metadata program, final blocks, and receipts read from an RPC server as a validator of the bridge would.
//
// A validator's clock cannot be moved. So it stops halfway and starts again from the same accounts, with one change:
// the two proposals were made two days earlier. The programs themselves are the ones that get deployed.
import child from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { promisify } from 'node:util';
import { createKeyPairFromBytes, createSolanaRpc, getAddressFromPublicKey, getBase64EncodedWireTransaction, getSignatureFromTransaction } from '@solana/kit';
import { Wallet, hexlify, randomBytes } from 'ethers';
import * as p from '../../protocol/protocol.mjs';
import * as x from '../src/xfn.mjs';

const work = process.env.WORK;
if (!work) throw new Error('Run this through run.sh.');
const URL = 'http://127.0.0.1:8899';
const REMOTE = 1n;
const UNIT = 1_000_000n;
const DELAY = 2n * 86_400n;
const run = promisify(child.execFile);
const rpc = createSolanaRpc(URL);

let failures = 0;
const check = (label, ok, detail = '') => {
  if (!ok) failures++;
  console.log(`${ok ? 'ok  ' : 'FAIL'} ${label}${detail === '' ? '' : `  [${detail}]`}`);
};
const sleep = (ms) => new Promise((resolve) => { setTimeout(resolve, ms); });

// ---------------------------------------------------------------- validator
let validator;
async function startValidator(name, ...args) {
  const log = path.join(work, `${name}.log`);
  // Eight ticks instead of 64 for each block: a block is final after about two seconds.
  validator = child.spawn('solana-test-validator', ['--ledger', path.join(work, name), '--ticks-per-slot', '8', '--bind-address', '127.0.0.1', ...args], { stdio: ['ignore', fs.openSync(log, 'w'), fs.openSync(log, 'a')] });
  for (let i = 0; i < 90 && validator.exitCode === null; i++) {
    try { if (await rpc.getSlot({ commitment: 'finalized' }).send() > 0n) return; } catch { /* not up yet */ }
    await sleep(500);
  }
  throw new Error(`The validator did not start\n${fs.readFileSync(log, 'utf8').slice(-2000)}`);
}
async function stopValidator() {
  if (!validator || validator.exitCode !== null) return;
  const gone = new Promise((resolve) => { validator.once('exit', resolve); });
  validator.kill('SIGTERM');
  await gone;
}
process.on('exit', () => validator?.kill('SIGKILL'));
for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, () => process.exit(1));

// ---------------------------------------------------------------- accounts and transactions
const keys = new Map();
const file = (name) => path.join(work, `${name}.json`);
const account = async (name) => {
  await run('solana-keygen', ['new', '--no-bip39-passphrase', '--silent', '-o', file(name)]);
  const pair = await createKeyPairFromBytes(Uint8Array.from(JSON.parse(fs.readFileSync(file(name), 'utf8'))));
  const a = await getAddressFromPublicKey(pair.publicKey);
  keys.set(a, pair);
  return a;
};
const [deployer, admin, alice, relayer, bob, nobody] = await Promise.all(['deployer', 'admin', 'alice', 'relayer', 'bob', 'nobody'].map(account));

async function send(...instructions) {
  const signers = [...new Set(instructions.flatMap((i) => i.accounts.filter((a) => a.role >= 2).map((a) => a.address)))];
  if (!signers.length) signers.push(relayer);
  const { value: lifetime } = await rpc.getLatestBlockhash({ commitment: 'confirmed' }).send();
  const tx = await x.transaction({ instructions, payer: signers[0], signers: signers.map((a) => keys.get(a)), lifetime });
  const signature = getSignatureFromTransaction(tx);
  await rpc.sendTransaction(getBase64EncodedWireTransaction(tx), { encoding: 'base64', preflightCommitment: 'confirmed' }).send();
  for (;;) {
    const { value: [status] } = await rpc.getSignatureStatuses([signature]).send();
    if (status?.err) throw new Error(`Failed: ${JSON.stringify(status.err, (k, v) => (typeof v === 'bigint' ? String(v) : v))}`);
    if (status?.confirmationStatus === 'finalized') return signature;
    await sleep(200);
  }
}
const data = async (a) => {
  const { value } = await rpc.getAccountInfo(a, { encoding: 'base64' }).send();
  return value && Buffer.from(value.data[0], 'base64');
};
const receiptFrom = async (signature, name, of) => {
  const transaction = await rpc.getTransaction(signature, { encoding: 'json', commitment: 'finalized', maxSupportedTransactionVersion: 0 }).send();
  const { blockhash } = await rpc.getBlock(transaction.slot, { transactionDetails: 'none', rewards: false, commitment: 'finalized', maxSupportedTransactionVersion: 0 }).send();
  return x.receiptOf({ signature, transaction, blockhash, name, account: of });
};

// ---------------------------------------------------------------- deployment
await startValidator('first', '--bpf-program', x.METADATA_PROGRAM, path.join(work, 'metadata.so'));
for (const a of [deployer, admin, alice, relayer]) await run('solana', ['airdrop', '100', a, '--url', URL, '--keypair', file('deployer')]);
const records = path.join(work, 'deployments.json');
const deploy = async (...args) => {
  try {
    const { stdout } = await run(process.execPath, [path.resolve(import.meta.dirname, '../deploy/deploy.mjs'), ...args, '--payer', file('deployer'), '--records', records]);
    return { ok: true, output: stdout };
  } catch (error) { return { ok: false, output: `${error.stdout}${error.stderr}` }; }
};
const plan = await deploy('token', 'local', '--admin', admin);
check('a plan sends nothing', plan.ok && plan.output.includes('Nothing was sent') && !fs.existsSync(records), plan.ok ? '' : plan.output);
const deployed = await deploy('token', 'local', '--admin', admin, '--broadcast');
check('the token deploys, with its metadata, and passes its checks', deployed.ok, deployed.ok ? '' : deployed.output);
if (!deployed.ok) process.exit(1);
const { mint } = JSON.parse(fs.readFileSync(records, 'utf8')).local.token;
// As a run leaves its records if it stops right after sending the transaction, before that is in a block and after.
const saved = fs.readFileSync(records, 'utf8');
const interrupted = (change) => {
  const all = JSON.parse(saved);
  Object.assign(all.local.token, change);
  fs.writeFileSync(records, JSON.stringify(all));
};
// The address of a key that holds nothing: an address with a letter changed is not always one of 32 bytes.
interrupted({ mint: nobody, sentUntil: '999999999' });
const early = await deploy('token', 'local', '--admin', admin, '--broadcast');
check('an interrupted run never leads to a second token', !early.ok && early.output.includes('may still create'), early.ok ? '' : early.output.trim());
interrupted({ sentUntil: '999999999' });
const again = await deploy('token', 'local', '--admin', admin, '--broadcast');
check('running it again changes nothing', again.ok && fs.readFileSync(records, 'utf8') === saved, again.ok ? '' : again.output);

const groups = ['a', 'b'].map(() => Array.from({ length: 16 }, () => Wallet.createRandom()));
const names = groups.map((g) => g.map((w) => w.address).join(','));
const bridged = await deploy('bridge', 'local', '--remote-chain', String(REMOTE), '--validators-a', names[0], '--quorum-a', '16',
  '--validators-b', names[1], '--quorum-b', '16', '--broadcast');
check('the bridge deploys with the largest groups and passes its checks', bridged.ok, bridged.ok ? '' : bridged.output);
if (!bridged.ok) process.exit(1);
const bridge = await x.Bridge.at(mint, deployer);
let refused = false;
try { await run('solana', ['program', 'set-upgrade-authority', x.BRIDGE, '--new-upgrade-authority', deployer, '--skip-new-upgrade-authority-signer-check', '--url', URL, '--keypair', file('deployer')]); } catch { refused = true; }
check('not even the deployer can change a program', refused);

const { proposals } = x.controller;
const [chain, minter] = [proposals.chain(REMOTE, 1), proposals.bridgeMinter(bridge.address)];
await send(await x.controller.propose({ admin, mint, proposal: chain }), await x.controller.propose({ admin, mint, proposal: minter }));
await send(await x.createTokenAccount({ payer: relayer, owner: alice, mint }), await x.transferXfn({ mint, from: admin, to: await x.tokenAccountOf(mint, alice), amount: 1_000n * UNIT }));

// ---------------------------------------------------------------- two days later
const snapshot = path.join(work, 'accounts');
fs.mkdirSync(snapshot);
const everything = [
  ...await rpc.getProgramAccounts(x.CONTROLLER, { encoding: 'base64' }).send(), ...await rpc.getProgramAccounts(x.BRIDGE, { encoding: 'base64' }).send(),
];
const others = [mint, await x.metadataOf(mint), bridge.vault, ...await Promise.all([admin, alice].map((owner) => x.tokenAccountOf(mint, owner))), deployer, admin, alice, relayer];
for (const pubkey of others) everything.push({ pubkey, account: (await rpc.getAccountInfo(pubkey, { encoding: 'base64' }).send()).value });
const waiting = new Map([[await x.controller.pendingOf(mint, chain), 18], [await x.controller.pendingOf(mint, minter), 41]]);
let moved = 0;
for (const { pubkey, account: a } of everything) {
  const bytes = Buffer.from(a.data[0], 'base64');
  if (waiting.has(pubkey)) {
    const at = waiting.get(pubkey);
    bytes.writeBigUInt64LE(bytes.readBigUInt64LE(at) - DELAY, at);
    moved++;
  }
  fs.writeFileSync(path.join(snapshot, `${pubkey}.json`), `{"pubkey":"${pubkey}","account":{"lamports":${a.lamports},"data":["${bytes.toString('base64')}","base64"],"owner":"${a.owner}","executable":false,"rentEpoch":18446744073709551615,"space":${bytes.length}}}`);
}
if (moved !== 2) throw new Error('The proposals were not found');
await stopValidator();
const programs = path.resolve(import.meta.dirname, '../target/deploy');
await startValidator('second', '--account-dir', snapshot, '--upgradeable-program', x.CONTROLLER, path.join(programs, 'xfn_controller.so'), 'none',
  '--upgradeable-program', x.BRIDGE, path.join(programs, 'xfn_bridge.so'), 'none');
await send(...await Promise.all([chain, minter].map((proposal) => x.controller.activate({ caller: relayer, mint, proposal, payer: admin }))));
const remote = { bridge: p.evmParty('0x1111111111111111111111111111111111111111'), token: p.evmParty('0xd608fF4B43348891217Aa03AF054D85f8e1BC464') };
await send(await bridge.setCounterpart({ admin, counterpartChainId: REMOTE, ...remote }));
const state = x.readBridge(await data(bridge.address));
check('governance appoints and pairs the bridge', x.readConfig(await data(await x.configOf(mint))).bridgeMinter === bridge.address && state.counterpartBridge === remote.bridge);

// ---------------------------------------------------------------- Solana to the other chain
const now = () => BigInt(Math.floor(Date.now() / 1000));
const receipt = () => ({ transactionReference: hexlify(randomBytes(32)), index: 7, blockNumber: 21_000_000n, blockHash: hexlify(randomBytes(32)) });
const certify = async (stage, id, evidence, a, b) => {
  const attestation = await bridge.attestation({ state, stage, id, evidence, validUntil: now() + 3600n });
  const signatures = [a, b].flatMap((count, g) => groups[g].slice(0, count).map((w, index) => ({ groupB: g === 1, index, signature: p.signDigest(attestation.digest, [w])[0] })));
  const parts = [];
  for (let i = 0; i < signatures.length; i += 10) parts.push(signatures.slice(i, i + 10));
  // Validators can send theirs at the same time, in any order.
  await Promise.all(parts.map((part) => send(x.computeLimit(400_000), bridge.certify({ payer: relayer, attestation, signatures: part }))));
  return { certificate: attestation.address, certificatePayer: relayer };
};
const supply = async () => (await data(mint)).readBigUInt64LE(36);
const balance = async (owner) => (await data(await x.tokenAccountOf(mint, owner)))?.readBigUInt64LE(64) ?? 0n;

const preimage = hexlify(randomBytes(32));
const deposit = await x.depositOf(bridge.address, alice, 1);
const lockSignature = await send(await bridge.lock({
  payer: alice, depositor: alice, sequence: 1, recipient: p.evmParty(Wallet.createRandom().address), amount: 100n * UNIT, hashlock: p.hashlockOf(preimage),
  refundAfter: now() + 3600n, burnBefore: now() + 7200n,
}));
const locked = x.readDeposit(await data(deposit), bridge, state);
check('a validator reads the locked transfer from the ledger', locked.status === 'locked' && locked.transfer.depositor === x.partyOf(alice) && locked.transfer.amount === 100n * UNIT);
const lockReceipt = await receiptFrom(lockSignature, 'lock', deposit);
check('and its receipt', lockReceipt.index === 0 && lockReceipt.blockNumber > 0n && /^0x[0-9a-f]{64}$/.test(lockReceipt.blockHash));
const registryReceipt = receipt();
const evidence = p.receiptHash(registryReceipt);
await send(bridge.markProcessing({ deposit, registryReceipt, ...await certify('REGISTRY_FINALIZED', locked.id, evidence, 16, 0) }));
const burnSignature = await send(x.computeLimit(200_000), await bridge.burn({ deposit, preimage, counterpartChainId: REMOTE, ...await certify('AUTHORIZE_BURN', locked.id, evidence, 0, 16) }));
check('16 signatures of group B and the secret burn it', await supply() === 9_999_900n * UNIT);
check('the receipt of the burn counts the instruction before it', (await receiptFrom(burnSignature, 'burn', deposit)).index === 1);

// ---------------------------------------------------------------- the other chain to Solana
const transfer = {
  sourceChainId: REMOTE, sourceBridge: remote.bridge, sourceToken: remote.token, destinationChainId: state.localChainId, destinationBridge: bridge.party,
  destinationToken: x.partyOf(mint), nonce: 2n ** 200n, depositor: p.evmParty(Wallet.createRandom().address), recipient: x.partyOf(bob), amount: 250n * UNIT,
  minimumRecipientAmount: 250n * UNIT, hashlock: hexlify(randomBytes(32)), refundAfter: now() + 3600n, burnBefore: now() + 7200n,
};
const id = p.transferId(transfer);
const there = receipt();
await send(await bridge.register({ payer: relayer, transfer, lockReceipt: there, ...await certify('LOCK_FINALIZED', id, p.receiptHash(there), 16, 0) }));
const burnReceipt = receipt();
const certificate = await certify('BURN_FINALIZED', id, p.evidenceHash(burnReceipt, 5n * UNIT), 16, 16);
const mintSignature = await send(x.computeLimit(300_000), await x.createTokenAccount({ payer: relayer, owner: bob, mint }),
  await bridge.mintTransfer({ payer: relayer, id, recipient: bob, counterpartChainId: REMOTE, burnReceipt, supplyAfterBurn: 5n * UNIT, ...certificate }));
const minted = await rpc.getTransaction(mintSignature, { encoding: 'json', commitment: 'finalized', maxSupportedTransactionVersion: 0 }).send();
check('32 signatures mint to a wallet that never held anything', await balance(bob) === 250n * UNIT, `${minted.meta.computeUnitsConsumed} compute units`);
check('the certificate is used up', await data(certificate.certificate) === null);
check('all XFN is accounted for', await supply() === await balance(admin) + await balance(alice) + await balance(bob), `${await supply() / UNIT} XFN`);

await stopValidator();
console.log(failures ? `\n${failures} checks failed` : '\nall checks passed');
process.exitCode = failures ? 1 : 0;
