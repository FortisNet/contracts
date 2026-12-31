// What needs no network: names of things, and what the deployment script refuses. The contracts themselves are tested
// on a real node, in ../integration.
import assert from 'node:assert/strict';
import test from 'node:test';
import algosdk from 'algosdk';
import { Wallet } from 'ethers';
import { readOptions } from '../deploy/deploy.mjs';
import * as x from '../src/xfn.mjs';

const admin = algosdk.generateAccount().addr.toString();
const members = (count) => Array.from({ length: count }, () => Wallet.createRandom().address);

test('names accounts, assets and transactions by their 32 bytes', () => {
  assert.equal(x.addressOf(x.partyOf(admin)), admin);
  // The first character, because the last one carries two bits that do not count.
  assert.throws(() => x.partyOf(`${admin.startsWith('A') ? 'B' : 'A'}${admin.slice(1)}`), 'a wrong checksum');
  assert.equal(x.assetParty(31_566_704n), `0x${'0'.repeat(56)}01e1ab70`);
  const transaction = algosdk.makePaymentTxnWithSuggestedParamsFromObject({
    sender: admin, receiver: admin, amount: 1,
    suggestedParams: { fee: 1000, minFee: 1000, flatFee: true, firstValid: 1, lastValid: 2, genesisHash: new Uint8Array(32).fill(1) },
  });
  assert.equal(x.transactionReference(transaction.txID()), `0x${Buffer.from(transaction.rawTxID()).toString('hex')}`);
  assert.throws(() => x.transactionReference('short'));
});

test('lists validators in the order the bridge wants', () => {
  const list = members(5);
  const sorted = list.map((a) => a.toLowerCase().slice(2)).sort().join('');
  assert.equal(Buffer.from(x.group(list)).toString('hex'), sorted);
});

test('the deployment script refuses what cannot be right', () => {
  const token = ['token', 'testnet', '--admin', admin];
  assert.equal(readOptions(token).genesisUnits, 10_000_000_000_000n);
  assert.equal(readOptions(token).broadcast, false);
  for (const [argv, reason] of [
    [['token', 'nonet', '--admin', admin], /Usage/], [['token', 'testnet'], /--admin/], [['token', 'testnet', '--admin', algosdk.ALGORAND_ZERO_ADDRESS_STRING], /--admin/],
    [[...token, '--genesis', '2000000001'], /--genesis/], [[...token, '--genesis', '1.5'], /--genesis/],
  ]) assert.throws(() => readOptions(argv, () => undefined), reason);
  // Without --admin, the account that pays administers: the one in DEPLOYER_MNEMONIC if that is set, not another.
  assert.equal(readOptions(['token', 'testnet'], () => ({ address: admin })).admin, admin);
  const paying = algosdk.generateAccount();
  process.env.DEPLOYER_MNEMONIC = algosdk.secretKeyToMnemonic(paying.sk);
  try { assert.equal(readOptions(['token', 'testnet']).admin, paying.addr.toString()); } finally { delete process.env.DEPLOYER_MNEMONIC; }

  const bridge = (a, qa, b, qb, chain = '1') => readOptions(['bridge', 'testnet', '--admin', admin, '--remote-chain', chain,
    '--validators-a', a.join(','), '--quorum-a', String(qa), '--validators-b', b.join(','), '--quorum-b', String(qb)]);
  const [a, b] = [members(16), members(16)];
  assert.equal(bridge(a, 12, b, 12).quorumA, 12);
  assert.throws(() => bridge(a, 13, b, 12), /at most 24/);
  assert.throws(() => bridge(a, 17, b, 1), /--quorum-a/);
  assert.throws(() => bridge(members(17), 1, b, 1), /1 to 16/);
  assert.throws(() => bridge(a, 1, [a[0].toLowerCase()], 1), /overlap/);
  assert.throws(() => bridge(a, 1, b, 1, '1103806595355'), /--remote-chain/, 'the bridge\'s own chain');
});

test('the metadata that will be published is what the controller names', async () => {
  const { checkLocal, render, ASSET_URL } = await import('../deploy/metadata.mjs');
  assert.equal(ASSET_URL, 'https://token.fortisnet.io/algorand#arc3');
  assert.equal(checkLocal().metadata.unitName, 'XFN');
  // The published file names the controller, as ARC-62 asks, and is otherwise the file here.
  const { file, hash } = render(3749374065n);
  assert.deepEqual(JSON.parse(file), { ...checkLocal().metadata, properties: { 'arc-62': { 'application-id': 3749374065 } } });
  assert.match(hash, /^[0-9a-f]{64}$/);
  assert.notEqual(hash, render(3749374066n).hash);
  assert.throws(() => render(0), /above zero/);
});

test('the wallet script writes an account once, for its owner alone', async () => {
  const { makeWallet, readWallet } = await import('../deploy/wallet.mjs');
  const fs = await import('node:fs');
  const file = `${fs.mkdtempSync(`${(await import('node:os')).tmpdir()}/xfn-`)}/.env`;
  assert.equal(readWallet(file), undefined);
  const made = makeWallet(file);
  assert.equal(readWallet(file).address, made);
  assert.equal(fs.statSync(file).mode & 0o777, 0o600);
  const before = fs.readFileSync(file, 'utf8');
  assert.throws(() => makeWallet(file), /exists already/);
  assert.equal(fs.readFileSync(file, 'utf8'), before);
  fs.rmSync(file);
});
