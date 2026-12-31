import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { Constr, Data, credentialToAddress, getAddressDetails } from '@lucid-evolution/lucid';
import { Wallet } from 'ethers';
import * as p from '../../protocol/protocol.mjs';
import { isIntendedMetadata, readOptions } from '../deploy/deploy.mjs';
import * as x from '../src/xfn.mjs';
import { KEY_NAME, SEED_NAME, addressOf, makeWallet, readWallet } from '../deploy/wallet.mjs';
import { PLACEHOLDER, engine, find, idOf, nonceOf, rateOf } from '../deploy/vanity.mjs';

const fixtures = fs.readFileSync(new URL('../lib/xfn/bridge/fixtures.ak', import.meta.url), 'utf8');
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

test('the token depends on nothing of the bridge', () => {
  // The bridge is built on the token and can be replaced. The token has to stand without it.
  const root = new URL('../', import.meta.url);
  const files = (folder) => fs.readdirSync(new URL(folder, root), { recursive: true }).filter((name) => name.endsWith('.ak')).map((name) => `${folder}${name}`);
  const imports = (file) => [...fs.readFileSync(new URL(file, root), 'utf8').matchAll(/^use ([\w/]+)/gm)].map(([, module]) => module);
  const token = [...files('lib/xfn/token/'), ...files('validators/token/')];
  const bridge = [...files('lib/xfn/bridge/'), ...files('validators/bridge/')];
  assert.ok(token.length >= 8 && bridge.length >= 6, 'the folders are where they were');
  assert.equal(files('lib/').length + files('validators/').length, token.length + bridge.length, 'every file is on one side or the other');
  const own = /^(aiken|cardano)\/|^xfn\/token\/|^token\//;
  for (const file of token) {
    for (const module of imports(file)) assert.match(module, own, `${file} imports ${module}`);
  }
  assert.ok(bridge.some((file) => imports(file).some((module) => module.startsWith('xfn/token/'))), 'the bridge builds on the token');
});

test('the record of mints is rebuilt from what spent the state', async () => {
  const [first, second] = ['11', '22'].map((byte) => `0x${byte.repeat(32)}`);
  const burn = (byte, index) => ({ transactionReference: `0x${byte.repeat(32)}`, index });
  const address = new Constr(0, [new Constr(0, ['a1'.repeat(28)]), new Constr(1, [])]);
  const minting = (id, { transactionReference, index }) => Data.to(new Constr(0, [
    new Constr(0, [id.slice(2), 1n, transactionReference.slice(2), BigInt(index), address, 1000n, 990n]), [],
  ]));
  const burning = Data.to(new Constr(0, [new Constr(1, [first.slice(2), 1n, 500n]), []]));
  const pausing = Data.to(new Constr(8, []));
  assert.deepEqual(x.mintIn(minting(first, burn('d1', 4))), { id: first, burnId: x.burnIdOf(1n, burn('d1', 4)) });
  assert.equal(x.mintIn(burning), null);
  assert.equal(x.mintIn(pausing), null);
  const kept = new x.Minted();
  await kept.add(first, x.burnIdOf(1n, burn('d1', 4)));
  await kept.add(second, x.burnIdOf(1n, burn('d2', 0)));
  const rebuilt = await x.Minted.from([pausing, minting(first, burn('d1', 4)), burning, minting(second, burn('d2', 0)), pausing]);
  assert.equal(rebuilt.root, kept.root);
  assert.notEqual((await x.Minted.from([minting(second, burn('d2', 0)), minting(first, burn('d1', 4))])).root, '0'.repeat(64));
  assert.equal((await x.Minted.from([minting(second, burn('d2', 0)), minting(first, burn('d1', 4))])).root, kept.root, 'the order does not change the record');
  assert.notEqual((await x.Minted.from([minting(first, burn('d1', 4))])).root, kept.root);
  await assert.rejects(x.Minted.from([minting(first, burn('d1', 4)), minting(first, burn('d3', 0))]));
});

test('names the asset as explorers do, and tells the registry what the metadata says', () => {
  // The test vectors of CIP-14.
  assert.equal(x.fingerprint('7eae28af2208be856f7a119668ae52a49b73725e326dc16579dcc373'), 'asset1rjklcrnsdzqp65wjgrg55sy9723kw09mlgvlc3');
  assert.equal(x.fingerprint('7eae28af2208be856f7a119668ae52a49b73725e326dc16579dcc373', '504154415445'), 'asset13n25uv0yaf5kus35fm2k86cqy60z58d9xmde92');
  const entry = x.registryEntry({ hash: 'C0'.repeat(28) });
  assert.equal(entry.subject, `${'c0'.repeat(28)}0014df1058464e`);
  assert.equal(entry.fingerprint, x.fingerprint('c0'.repeat(28), x.NAMES.xfn));
  assert.deepEqual([entry.name, entry.ticker, entry.decimals, entry.url, entry.description], [x.METADATA.name, 'XFN', 6, x.METADATA.url, x.METADATA.description]);
});

test('a nonce is found that gives the policy an ID of a wanted form', async (t) => {
  // The trying is done in C. Where there is no compiler the deployment does not need it either.
  try { engine(); } catch (error) { return t.skip(error.message.split(':')[0]); }
  const seed = { txHash: 'ab'.repeat(32), outputIndex: 3 };
  const policyOf = (nonce) => x.controllerScript({ config: () => ({ network: 'Mainnet' }) }, seed, nonce).hash;
  const applied = x.controllerApplied(seed, PLACEHOLDER);
  // The short way of hashing gives what the library gives, also for a nonce beyond 32 bits.
  for (const number of [0, 77, 2 ** 40 + 7]) assert.equal(await idOf(applied, number), policyOf(nonceOf(number)));
  assert.equal(nonceOf(2 ** 40 + 7), '0000010000000007');
  const found = await find(applied, { prefix: 'd60', suffix: '4a', threads: 2 });
  assert.ok(found.policy.startsWith('d60') && found.policy.endsWith('4a') && found.policy.length === 56);
  assert.equal(policyOf(found.nonce), found.policy);
  assert.equal(nonceOf(found.number), found.nonce);
  // From the number that was found, one thread finds it again at once, and from the next one another.
  assert.equal((await find(applied, { prefix: 'd60', suffix: '4a', from: found.number })).number, found.number);
  assert.notEqual((await find(applied, { prefix: 'd60', suffix: '4a', from: BigInt(found.number) + 1n })).number, found.number);
  assert.ok(await rateOf(applied, 1, 1) > 1000);
  await assert.rejects(find(applied, { prefix: 'xyz' }), /hexadecimal/);
  await assert.rejects(find('00', { prefix: 'd6' }), /Not a script/);
  // The nonce changes the ID and nothing else, and no nonce is a nonce too.
  assert.notEqual(policyOf(''), policyOf('00'));
  assert.equal(x.controllerScript({ config: () => ({ network: 'Mainnet' }) }, seed).hash, policyOf(''));
});

test('the metadata follows CIP-68', () => {
  const { index, fields: [metadata, version, extra] } = Data.from(Data.to(x.metadataData()));
  // Nothing of our own: the standard wants an empty constructor there, not nothing at all.
  assert.deepEqual([extra.index, extra.fields], [0, []]);
  const text = (name) => Buffer.from(metadata.get(Buffer.from(name).toString('hex')), 'hex').toString();
  assert.deepEqual([index, version, text('name'), text('ticker'), metadata.get(Buffer.from('decimals').toString('hex'))], [0, 1n, 'XFN', 'XFN', 6n]);
  assert.deepEqual([text('url'), text('github')], ['https://token.fortisnet.io', 'https://github.com/FortisNet']);
  assert.equal(text('description'), 'FortisNet Token (XFN) is a multichain digital token designed for the AI agent economy.');
  // The registry of CIP-26 takes a name of up to 50 characters, a description of up to 500 and a ticker of 2 to 9.
  assert.ok(x.METADATA.name.length <= 50 && x.METADATA.description.length <= 500 && /^.{2,9}$/.test(x.METADATA.ticker));
  assert.ok(text('logo').startsWith('https://') && x.METADATA.logo.length <= 64);
});

test('the deployment reads the metadata back and accepts only what was intended', () => {
  const read = (data) => x.metadataFrom(Data.to(data));
  const good = read(x.metadataData());
  assert.deepEqual(good, { version: 1n, values: x.METADATA });
  assert.ok(isIntendedMetadata(good));
  const [map] = Data.from(Data.to(x.metadataData())).fields;
  const hex = (value) => Buffer.from(value).toString('hex');
  const other = (change, version = 1n) => read(new Constr(0, [new Map([...map, ...change]), version, []]));
  for (const wrong of [
    other([[hex('ticker'), hex('XFM')]]), other([[hex('decimals'), 8n]]), other([[hex('extra'), hex('x')]]), other([], 2n),
    read(new Constr(0, [new Map([...map].slice(1)), 1n, []])), { ...good, utxo: { scriptRef: {} } },
  ]) assert.ok(!isIntendedMetadata(wrong), JSON.stringify(wrong, (_, v) => (typeof v === 'bigint' ? String(v) : v)));
  for (const nonsense of ['00', 'zz', Data.to(new Constr(1, [map, 1n, []])), Data.to(new Constr(0, [1n, 1n, []])), Data.to(new Constr(0, [map, 1n]))]) {
    assert.equal(x.metadataFrom(nonsense), null);
    assert.ok(!isIntendedMetadata(x.metadataFrom(nonsense) ?? {}));
  }
});

test('a wallet is made once, kept to its owner, and deploys and administers by default', () => {
  const folder = fs.mkdtempSync(path.join(os.tmpdir(), 'xfn-wallet-'));
  try {
    const file = path.join(folder, '.env');
    assert.throws(() => readWallet(file), /Make the wallet first/);
    const made = makeWallet(file);
    assert.equal(made.seed.split(' ').length, 24);
    assert.match(made.key, /^ed25519e_sk1[a-z0-9]+$/);
    assert.equal(fs.statSync(file).mode & 0o777, 0o600);
    const written = fs.readFileSync(file, 'utf8');
    assert.ok(written.includes(`${SEED_NAME}="${made.seed}"\n${KEY_NAME}=${made.key}\n`));
    assert.deepEqual(readWallet(file), made);
    // A file that is there is never written to, whatever it holds.
    assert.throws(() => makeWallet(file), /exists already\. Nothing was changed/);
    assert.equal(fs.readFileSync(file, 'utf8'), written);
    const other = path.join(folder, 'other.env');
    fs.writeFileSync(other, 'BLOCKFROST_PROJECT_ID=preprodabc\n');
    assert.throws(() => makeWallet(other), /exists already/);
    assert.equal(fs.readFileSync(other, 'utf8'), 'BLOCKFROST_PROJECT_ID=preprodabc\n');
    assert.throws(() => readWallet(other), /holds no wallet/);

    // The address is the one a wallet shows for the words: with its staking part, the first of the first account.
    const [main, testnet] = [addressOf(made, 'Mainnet'), addressOf(made, 'Preprod')];
    assert.ok(main.startsWith('addr1q') && testnet.startsWith('addr_test1q'));
    assert.equal(addressOf({ seed: made.seed }, 'Preprod'), testnet);
    // The key alone is the same key without the staking part, and a key that is not the words' own is refused.
    assert.ok(addressOf({ key: made.key }, 'Preprod').startsWith('addr_test1v'));
    assert.equal(getAddressDetails(addressOf({ key: made.key }, 'Preprod')).paymentCredential.hash, getAddressDetails(testnet).paymentCredential.hash);
    assert.throws(() => addressOf({ seed: made.seed, key: makeWallet(path.join(folder, 'second.env')).key }, 'Preprod'), /is not the key of/);
    assert.throws(() => addressOf({ seed: 'twenty four words they are not' }, 'Preprod'), /seed words of a wallet/);
    assert.throws(() => addressOf({ key: 'nonsense' }, 'Preprod'), /must be a key/);

    // With the wallet of .env, a deployment needs neither a key file nor an administrator: the wallet is both.
    const env = { [SEED_NAME]: made.seed, [KEY_NAME]: made.key };
    const token = readOptions(['token', 'testnet'], env);
    assert.deepEqual([token.admin, token.envWallet, token.adminCredential.type], [testnet, made, 'Key']);
    assert.equal(readOptions(['token', 'mainnet'], env).admin, main);
    assert.equal(readOptions(['token', 'testnet', '--admin', testAddress], env).admin, testAddress);
    assert.deepEqual(readOptions(['publish', 'testnet'], env).envWallet, made);
    assert.deepEqual(readOptions(['change', 'testnet', 'controller', '{"paused":true}', '--broadcast'], env).envWallet, made);
    assert.ok(readOptions(['token', 'testnet'], { [KEY_NAME]: made.key }).admin.startsWith('addr_test1v'));
    // A key file that is named is the one that counts, and then the administrator has to be named too.
    assert.equal(readOptions(['token', 'testnet', '--key-file', 'k', '--admin', testAddress], env).envWallet, undefined);
    assert.throws(() => readOptions(['token', 'testnet', '--key-file', 'k'], env), /--admin/);
    assert.throws(() => readOptions(['token', 'testnet'], {}), /deploy\/wallet\.mjs/);
    assert.throws(() => readOptions(['token', 'testnet'], { [KEY_NAME]: 'nonsense' }), /must be a key/);
  } finally {
    fs.rmSync(folder, { recursive: true, force: true });
  }
});

test('says about how much ada a deployment takes', () => {
  const [token, bridge] = [x.adaToDeploy('controller'), x.adaToDeploy('bridge')];
  // Most of it stays with the published script, at the ledger's price of a byte.
  assert.ok(token > 60_000_000n && token < 110_000_000n && bridge > 60_000_000n && bridge < 110_000_000n, `${token} ${bridge}`);
  assert.ok(x.adaToDeploy('controller', 8620n) > token + 40_000_000n);
});

test('the deployment refuses unclear input', () => {
  // Whatever wallet the one who runs the tests has is not part of them.
  delete process.env[KEY_NAME];
  delete process.env[SEED_NAME];
  const keys = (n) => Array.from({ length: n }, () => Wallet.createRandom().signingKey.compressedPublicKey).join(',');
  const token = ['token', 'testnet', '--admin', testAddress, '--key-file', 'k'];
  const bridge = [
    'bridge', 'testnet', '--admin', testAddress, '--key-file', 'k', '--remote-chain', '1', '--validators-a', keys(3), '--quorum-a', '2',
    '--validators-b', keys(3), '--quorum-b', '2',
  ];
  const change = ['change', 'testnet', 'controller', '{"paused":true}', '--from', testAddress];
  assert.equal(readOptions(['publish', 'testnet', '--key-file', 'k']).command, 'publish');
  assert.throws(() => readOptions(['publish', 'testnet']), /key-file/);
  assert.equal(readOptions(['registry', 'mainnet']).logo, 'registry/xfn.png');
  assert.equal(readOptions(token).genesisUnits, 10_000_000_000_000n);
  assert.deepEqual([readOptions(token).seed, readOptions(token).nonce], [undefined, '']);
  assert.equal(readOptions([...token, '--seed', `${'ab'.repeat(32)}#3`, '--nonce', '00ff']).nonce, '00ff');
  assert.equal(readOptions(bridge).validators.groupA.length, 3);
  assert.deepEqual(readOptions(change).change, { paused: true });
  const without = (argv, name) => argv.filter((v, i) => v !== name && argv[i - 1] !== name);
  const uncompressed = Wallet.createRandom().signingKey.publicKey;
  for (const argv of [
    [], ['token'], ['token', 'toString'], without(token, '--admin'), without(token, '--key-file'), [...token, '--genesis', '0'], [...token, '--genesis', '2000000001'],
    [...token, '--admin', alice], [...token, 'extra'], [...token, '--seed', 's'], [...token, '--nonce', 'xyz'], [...token, '--nonce', '0'], [...token, '--nonce', 'ab'.repeat(33)], without(bridge, '--remote-chain'), without(bridge, '--quorum-a'),
    [...bridge, '--quorum-a', '4'], [...bridge, '--quorum-b', '0'], [...bridge, '--validators-a', uncompressed], [...bridge, '--validators-a', keys(17)],
    [...bridge, '--validators-a', bridge[bridge.indexOf('--validators-b') + 1]], [...bridge, '--remote-chain', String(p.CHAIN_IDS.cardano.testnet)],
    without(change, '--from'), [...change, '--broadcast'], ['change', 'testnet', 'token', '{}', '--from', testAddress],
    ['change', 'testnet', 'bridge', '{"a":1,"b":2}', '--from', testAddress], ['change', 'testnet', 'bridge', 'nonsense', '--from', testAddress],
  ]) assert.throws(() => readOptions(argv), undefined, argv.join(' '));
  process.env.XFN_TEST_DELAY = '5';
  assert.throws(() => readOptions(token), /local network only/);
  delete process.env.XFN_TEST_DELAY;
});
