import assert from 'node:assert/strict';
import fs from 'node:fs';
import test from 'node:test';
import { Data, credentialToAddress } from '@lucid-evolution/lucid';
import { Wallet } from 'ethers';
import * as p from '../../protocol/protocol.mjs';
import { readOptions } from '../deploy/deploy.mjs';
import * as x from '../src/xfn.mjs';

const fixtures = fs.readFileSync(new URL('../lib/xfn/fixtures.ak', import.meta.url), 'utf8');
const key = (hash) => ({ type: 'Key', hash: hash.repeat(28) });
const alice = credentialToAddress('Mainnet', key('a1'), key('57'));
const testAddress = credentialToAddress('Preprod', key('a1'));

test('names addresses, tokens and nonces like the scripts', () => {
  // The scripts pass their tests with these same values.
  assert.match(fixtures, new RegExp(`depositor: #"${x.partyOf(alice).slice(2)}"`));
  assert.match(fixtures, new RegExp(`bridge_party =\\s+#"${x.partyOf(credentialToAddress('Mainnet', { type: 'Script', hash: 'b0'.repeat(28) })).slice(2)}"`));
  assert.match(fixtures, new RegExp(`xfn_party =\\s+#"${x.tokenParty('c0'.repeat(28)).slice(2)}"`));
  assert.ok(fixtures.replaceAll('_', '').includes(`nonce: ${x.nonceOf({ txHash: 'ee'.repeat(32), outputIndex: 3 })}`));
  assert.notEqual(x.partyOf(alice), x.partyOf(credentialToAddress('Mainnet', key('a1'))));
  assert.notEqual(x.partyOf(testAddress), x.partyOf(credentialToAddress('Mainnet', key('a1'))));
  assert.throws(() => x.partyOf('addr1nonsense'));
  assert.throws(() => x.partyOf('stake1uyehkck0lajq8gr28t9uxnuvgcqrc6070x3k9r8048z8y5gh6ffgw'));
});

test('puts exactly a quorum of signatures in the members\' places', () => {
  const wallets = Array.from({ length: 6 }, () => Wallet.createRandom());
  const keys = wallets.map((w) => w.signingKey.compressedPublicKey);
  const validators = { groupA: keys.slice(0, 3), groupB: keys.slice(3), quorumA: 2, quorumB: 2 };
  const digest = p.hashlockOf('0x01');
  const by = (...members) => Object.fromEntries(members.map((i) => [keys[i], wallets[i].signingKey.sign(digest).serialized]));
  const make = (needs, signatures) => x.certificate({ validators, needs, epoch: 1, validUntil: 9, signatures }).fields;
  const [epoch, validUntil, a, b] = make('ab', by(0, 1, 2, 4, 5));
  assert.deepEqual([epoch, validUntil, a.map((s) => s.length), b.map((s) => s.length)], [1n, 9n, [128, 128, 0], [0, 128, 128]]);
  assert.deepEqual(make('b', by(0, 1, 3, 4))[2], []);
  assert.throws(() => make('ab', by(0, 1, 4)), /Group B needs 1 more/);
  assert.throws(() => make('a', by(3, 4, 5)), /Group A needs 2 more/);
});

test('proves that a mint is new, and forgets one that failed', async () => {
  const minted = new x.Minted();
  assert.equal(minted.root, '0'.repeat(64));
  const [id, burn] = ['11', '22'].map((byte) => `0x${byte.repeat(32)}`);
  const [first, second] = await minted.add(id, burn);
  assert.deepEqual([first, second.length], [[], 1]);
  const { root } = minted;
  await assert.rejects(minted.add(id, `0x${'33'.repeat(32)}`));
  const other = ['44', '55'].map((byte) => `0x${byte.repeat(32)}`);
  await minted.add(...other);
  assert.notEqual(minted.root, root);
  await minted.remove(...other);
  assert.equal(minted.root, root);
});

test('the metadata follows CIP-68', () => {
  const { index, fields: [metadata, version] } = Data.from(Data.to(x.metadataData()));
  const text = (name) => Buffer.from(metadata.get(Buffer.from(name).toString('hex')), 'hex').toString();
  assert.deepEqual([index, version, text('name'), text('ticker'), metadata.get(Buffer.from('decimals').toString('hex'))], [0, 1n, 'FortisNet', 'XFN', 6n]);
  assert.ok(text('logo').startsWith('https://') && x.METADATA.logo.length <= 64);
});

test('the deployment refuses unclear input', () => {
  const keys = (n) => Array.from({ length: n }, () => Wallet.createRandom().signingKey.compressedPublicKey).join(',');
  const token = ['token', 'testnet', '--admin', testAddress, '--key-file', 'k'];
  const bridge = [
    'bridge', 'testnet', '--admin', testAddress, '--key-file', 'k', '--remote-chain', '1', '--validators-a', keys(3), '--quorum-a', '2',
    '--validators-b', keys(3), '--quorum-b', '2',
  ];
  const change = ['change', 'testnet', 'controller', '{"paused":true}', '--from', testAddress];
  assert.equal(readOptions(token).genesisUnits, 10_000_000_000_000n);
  assert.equal(readOptions(bridge).validators.groupA.length, 3);
  assert.deepEqual(readOptions(change).change, { paused: true });
  const without = (argv, name) => argv.filter((v, i) => v !== name && argv[i - 1] !== name);
  const uncompressed = Wallet.createRandom().signingKey.publicKey;
  for (const argv of [
    [], ['token'], ['token', 'toString'], without(token, '--admin'), without(token, '--key-file'), [...token, '--genesis', '0'], [...token, '--genesis', '2000000001'],
    [...token, '--admin', alice], [...token, 'extra'], [...token, '--seed', 's'], without(bridge, '--remote-chain'), without(bridge, '--quorum-a'),
    [...bridge, '--quorum-a', '4'], [...bridge, '--quorum-b', '0'], [...bridge, '--validators-a', uncompressed], [...bridge, '--validators-a', keys(17)],
    [...bridge, '--validators-a', bridge[bridge.indexOf('--validators-b') + 1]], [...bridge, '--remote-chain', String(p.CHAIN_IDS.cardano.testnet)],
    without(change, '--from'), [...change, '--broadcast'], ['change', 'testnet', 'token', '{}', '--from', testAddress],
    ['change', 'testnet', 'bridge', '{"a":1,"b":2}', '--from', testAddress], ['change', 'testnet', 'bridge', 'nonsense', '--from', testAddress],
  ]) assert.throws(() => readOptions(argv), undefined, argv.join(' '));
  process.env.XFN_TEST_DELAY = '5';
  assert.throws(() => readOptions(token), /local network only/);
  delete process.env.XFN_TEST_DELAY;
});
