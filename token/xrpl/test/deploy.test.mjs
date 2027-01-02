// Tests of the deploy scripts' own logic. What they do on a ledger is tested in ../integration.
import assert from 'node:assert/strict';
import child from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { Wallet, isValidClassicAddress } from 'xrpl';
import * as deploy from '../deploy/deploy.mjs';
import * as handover from '../deploy/handover.mjs';
import * as ledger from '../deploy/ledger.mjs';
import * as metadata from '../deploy/metadata.mjs';
import * as wallet from '../deploy/wallet.mjs';

const account = () => Wallet.generate().classicAddress;
const folder = (t) => {
  const made = fs.mkdtempSync(path.join(os.tmpdir(), 'xfn-xrpl-'));
  t.after(() => fs.rmSync(made, { recursive: true }));
  return made;
};
const script = (name, args, env = {}) => child.spawnSync(process.execPath, [path.join(import.meta.dirname, '../deploy', name), ...args],
  { env: { ...process.env, ...env }, encoding: 'utf8' });

test('the wallet script makes two accounts, keeps their seeds in a private file, and prints none', (t) => {
  const file = path.join(folder(t), '.env');
  const made = script('wallet.mjs', [], { XFN_DEPLOY_ENV: file });
  assert.equal(made.status, 0, made.stderr);
  assert.equal(fs.statSync(file).mode & 0o777, 0o600);
  const text = fs.readFileSync(file, 'utf8');
  const shown = [...made.stdout.matchAll(/\br[1-9A-HJ-NP-Za-km-z]{24,34}\b/g)].map((m) => m[0]).filter(isValidClassicAddress);
  assert.equal(new Set(shown).size, 2);
  const wallets = wallet.readWallets(file);
  assert.deepEqual([wallets.issuer.classicAddress, wallets.deployer.classicAddress], shown);
  for (const role of ['ISSUER', 'DEPLOYER']) {
    const seed = new RegExp(`^XFN_${role}_SEED=(s\\w+)$`, 'm').exec(text)[1];
    assert.ok(!`${made.stdout}${made.stderr}`.includes(seed), 'a seed was printed');
  }
  const listed = script('wallet.mjs', ['--show'], { XFN_DEPLOY_ENV: file });
  assert.ok(shown.every((address) => listed.stdout.includes(address)) && !/\bs[A-Za-z0-9]{20,}/.test(listed.stdout));

  // It never overwrites a file that is there.
  const again = script('wallet.mjs', [], { XFN_DEPLOY_ENV: file });
  assert.equal(again.status, 1);
  assert.match(again.stderr, /exists already\. Nothing was changed/);
  assert.equal(fs.readFileSync(file, 'utf8'), text);
  assert.equal(script('wallet.mjs', ['--nonsense'], { XFN_DEPLOY_ENV: file }).status, 1);
});

test('the wallet file is read strictly', (t) => {
  const file = path.join(folder(t), '.env');
  assert.equal(wallet.readWallets(file), undefined);
  assert.throws(() => wallet.needWallets(file), /There is no/);
  assert.match(script('wallet.mjs', ['--show'], { XFN_DEPLOY_ENV: file }).stderr, /Stopped: There is no/);
  const write = (text, mode = 0o600) => { fs.rmSync(file, { force: true }); fs.writeFileSync(file, text, { mode }); };
  const [a, b] = [Wallet.generate(), Wallet.generate()];
  write(`XFN_ISSUER_SEED=${a.seed}\nXFN_DEPLOYER_SEED="${b.seed}"\n`);
  assert.equal(wallet.needWallets(file).deployer.classicAddress, b.classicAddress);
  write(`XFN_ISSUER_SEED=${a.seed}\nXFN_DEPLOYER_SEED=${b.seed}\n`, 0o644);
  assert.throws(() => wallet.readWallets(file), /readable by you alone/);
  write(`XFN_ISSUER_SEED=${a.seed}\nXFN_DEPLOYER_SEED=${a.seed}\n`);
  assert.throws(() => wallet.readWallets(file), /same account twice/);
  write('XFN_ISSUER_SEED=notaseed\n');
  assert.throws(() => wallet.readWallets(file), /is not a seed/);
  // After the handover the issuer's seed is gone; what needs only the deployer still works.
  write(`XFN_DEPLOYER_SEED=${b.seed}\n`);
  assert.equal(wallet.needWallets(file, ['deployer']).issuer, undefined);
  assert.throws(() => wallet.needWallets(file), /has no XFN_ISSUER_SEED/);
  assert.match(script('wallet.mjs', ['--show'], { XFN_DEPLOY_ENV: file }).stdout, /issuer\s+\(no seed in the file\)/);
});

test('the wallet script takes the issuer that the search found, and only that one', (t) => {
  const dir = folder(t);
  const [file, found] = [path.join(dir, '.env'), path.join(dir, 'found.seed')];
  const issuer = Wallet.generate();
  const write = (text, mode = 0o600) => { fs.rmSync(found, { force: true }); fs.writeFileSync(found, text, { mode }); };
  const make = () => script('wallet.mjs', ['--issuer-from', found], { XFN_DEPLOY_ENV: file });
  assert.match(make().stderr, /There is no/);
  write(`# issuer address: ${account()}\nXFN_ISSUER_SEED=${issuer.seed}\n`);
  assert.match(make().stderr, /not of the address the file names/);
  write(`# issuer address: ${issuer.classicAddress}\nXFN_ISSUER_SEED=${issuer.seed}\n`, 0o644);
  assert.match(make().stderr, /readable by you alone/);
  write(`# issuer address: ${issuer.classicAddress}\n`);
  assert.match(make().stderr, /has no seed/);
  assert.ok(!fs.existsSync(file));
  write(`# issuer address: ${issuer.classicAddress}\nXFN_ISSUER_SEED=${issuer.seed}\n`);
  const made = make();
  assert.equal(made.status, 0, made.stderr);
  assert.ok(!made.stdout.includes(issuer.seed));
  const wallets = wallet.readWallets(file);
  assert.equal(wallets.issuer.classicAddress, issuer.classicAddress);
  assert.notEqual(wallets.deployer.classicAddress, issuer.classicAddress);
  assert.equal(fs.statSync(file).mode & 0o777, 0o600);
});

test('the deployment refuses unclear input', () => {
  assert.equal(deploy.readOptions(['testnet']).genesisUnits, 10_000_000_000_000n);
  assert.equal(deploy.readOptions(['mainnet', '--genesis', '2000000000']).genesisUnits, 2_000_000_000_000_000n);
  assert.equal(deploy.readOptions(['mainnet', '--genesis', '0', '--broadcast']).broadcast, true);
  assert.deepEqual(deploy.readOptions(['--help']), { help: true });
  for (const argv of [[], ['toString'], ['mainnet', 'testnet'], ['testnet', '--genesis', '2000000001'], ['testnet', '--genesis', '1.5'],
    ['testnet', '--genesis', '-1'], ['testnet', '--admin', account()], ['testnet', '--seed', 's']]) {
    assert.throws(() => deploy.readOptions(argv), undefined, argv.join(' '));
  }
});

test('the handover takes one kind of signers, and only addresses', () => {
  const list = (n) => Array.from({ length: n }, account);
  const issuer = account();
  const plain = handover.readOptions(['testnet', '--signers', list(3).join(','), '--quorum', '2']);
  assert.equal(plain.build(issuer).SignerQuorum, 2);
  const groups = handover.readOptions(['mainnet', '--validators-a', list(3).join(', '), '--quorum-a', '2', '--validators-b', list(3).join(','), '--quorum-b', '2']);
  assert.equal(groups.build(issuer).SignerQuorum, 5);
  assert.equal(groups.build(issuer).SignerEntries.length, 6);
  assert.deepEqual(handover.readOptions(['testnet', '--submit', 'a.hex', 'b.hex']).files, ['a.hex', 'b.hex']);
  assert.deepEqual(handover.readOptions(['--help']), { help: true });
  for (const argv of [['testnet'], ['nowhere', '--signers', list(1).join(','), '--quorum', '1'], ['testnet', '--signers', 'r123', '--quorum', '1'],
    ['testnet', '--signers', list(2).join(','), '--quorum', '1', '--validators-a', list(1).join(',')], ['testnet', '--submit'],
    ['testnet', 'extra', '--signers', list(1).join(','), '--quorum', '1']]) {
    assert.throws(() => handover.readOptions(argv), undefined, argv.join(' '));
  }
  assert.throws(() => plain.build(plain.signers.signers[0]), /distinct/);
  assert.throws(() => handover.readOptions(['testnet', '--signers', list(2).join(','), '--quorum', '3']).build(issuer), /Bad quorum/);
});

test('the record keeps what each run adds', (t) => {
  const file = path.join(folder(t), 'deployments.json');
  assert.deepEqual(ledger.readRecords(file), {});
  ledger.record(file, 'testnet', { issuer: 'rA', since: 5 });
  ledger.record(file, 'testnet', { transactions: { domain: 'AA' } });
  const kept = ledger.record(file, 'testnet', { transactions: { genesis: 'BB' }, genesisSupply: '1' });
  assert.deepEqual(kept, { issuer: 'rA', since: 5, transactions: { domain: 'AA', genesis: 'BB' }, genesisSupply: '1' });
  ledger.record(file, 'mainnet', { issuer: 'rB' });
  assert.deepEqual(ledger.readRecords(file), { testnet: kept, mainnet: { issuer: 'rB', transactions: {} } });
  assert.ok(!fs.existsSync(`${file}.tmp`));
  assert.throws(() => ledger.networkOf('devnet'), ledger.DeployError);
  assert.throws(() => ledger.networkOf('constructor'), ledger.DeployError);
  assert.equal(ledger.networkOf('mainnet').networkId, 0);
  assert.equal(ledger.whole(10_000_000_000_000n), '10,000,000');
});

test('the checks see each way an issuer can be wrong', () => {
  const sound = () => ({ faults: [], owns: 0, tickets: 0, signers: [], quorum: 0, masterKey: true, supply: 10_000_000_000_000n, others: [] });
  const failed = (s) => ledger.soundness(s).filter(([, passed]) => !passed).map(([label]) => label);
  assert.deepEqual(failed(sound()), []);
  assert.deepEqual(failed({ ...sound(), owns: 4, tickets: 3, signers: ['rA'], masterKey: false }), []);
  assert.deepEqual(failed({ ...sound(), faults: ['it can freeze a holder'] }), ['the issuer\'s settings are the intended ones']);
  assert.deepEqual(failed({ ...sound(), owns: 1 }), ['the issuer owns nothing but its signer list and its tickets']);
  assert.deepEqual(failed({ ...sound(), owns: 1, tickets: 2 }), ['the issuer owns nothing but its signer list and its tickets']);
  assert.deepEqual(failed({ ...sound(), others: ['USD'] }), ['the issuer issues XFN and nothing else']);
  assert.deepEqual(failed({ ...sound(), supply: 2_000_000_000_000_001n }), ['no more XFN exists than the cap of 2,000,000,000']);
  assert.deepEqual(failed({ ...sound(), masterKey: false }), ['somebody can sign for the issuer']);
  const genesis = (s, holds) => deploy.inspect(s, holds, 10_000_000_000_000n).at(-1)[1];
  assert.ok(genesis(sound(), { units: 10_000_000_000_000n }));
  assert.ok(!genesis(sound(), { units: 9n }) && !genesis(sound(), null) && !genesis({ ...sound(), supply: 1n }, { units: 1n }));
  assert.throws(() => ledger.report([['fine', true], ['wrong', false, 'why']]), /not what was intended/);
});

test('the domain file names the issuer, and the check wants exactly it online', async (t) => {
  const issuer = account();
  const text = metadata.render(issuer);
  assert.equal(text.split(issuer).length - 1, 4);
  for (const wanted of ['[[ACCOUNTS]]', '[[CURRENCIES]]', '[[ISSUERS]]', '[[TOKENS]]', 'code = "XFN"', 'currency = "XFN"',
    'desc = "FortisNet Token (XFN) is a multichain digital token designed for the AI agent economy."',
    'icon = "https://token.fortisnet.io/assets/xfn-token.png"', 'https://x.com/fortisnet', 'https://t.me/FortisNet']) assert.ok(text.includes(wanted), wanted);
  assert.throws(() => metadata.render('rNope'), /typed exactly/);
  assert.throws(() => metadata.render(undefined));
  assert.equal(metadata.TOML_URL, 'https://token.fortisnet.io/.well-known/xrp-ledger.toml');

  const file = path.join(folder(t), 'xrp-ledger.toml');
  assert.throws(() => metadata.checkLocal(issuer, file), /is missing/);
  fs.writeFileSync(file, metadata.render(account()));
  assert.throws(() => metadata.checkLocal(issuer, file), /is not the file for/);
  fs.writeFileSync(file, text);
  assert.ok(metadata.checkLocal(issuer, file).equals(Buffer.from(text)));

  // A website that serves what it is told to.
  const png = fs.readFileSync(path.join(import.meta.dirname, '../../algorand/metadata/xfn.png'));
  assert.equal(crypto.createHash('sha256').update(png).digest('hex'), metadata.LOGO_SHA256);
  const site = { toml: text, tomlType: 'application/toml', cors: '*', logo: png, logoType: 'image/png', status: 200 };
  const server = http.createServer((request, response) => {
    const isLogo = request.url === '/assets/xfn-token.png';
    response.writeHead(isLogo || request.url === '/.well-known/xrp-ledger.toml' ? site.status : 404,
      { 'content-type': isLogo ? site.logoType : site.tomlType, ...(site.cors ? { 'access-control-allow-origin': site.cors } : {}) });
    response.end(isLogo ? site.logo : site.toml);
  });
  await new Promise((resolve) => { server.listen(0, '127.0.0.1', resolve); });
  t.after(() => { server.close(); delete process.env.XFN_XRPL_TOML_URL; });
  process.env.XFN_XRPL_TOML_URL = `http://127.0.0.1:${server.address().port}/.well-known/xrp-ledger.toml`;
  assert.equal(await metadata.checkLive(issuer, file), process.env.XFN_XRPL_TOML_URL);
  site.tomlType = 'text/plain; charset=utf-8';
  await metadata.checkLive(issuer, file);
  for (const [change, message] of [
    [{ toml: `${text}\n` }, /is not metadata\/xrp-ledger.toml of this repository/], [{ tomlType: 'text/html' }, /application\/toml or text\/plain/],
    [{ cors: '' }, /Access-Control-Allow-Origin/], [{ status: 404 }, /answered HTTP 404/], [{ logoType: 'image/svg+xml' }, /image\/png/],
    [{ logo: Buffer.from('other') }, /is not the XFN logo/],
  ]) {
    const before = { ...site };
    Object.assign(site, change);
    await assert.rejects(metadata.checkLive(issuer, file), message);
    Object.assign(site, before);
  }
  process.env.XFN_XRPL_TOML_URL = 'http://127.0.0.1:1/.well-known/xrp-ledger.toml';
  await assert.rejects(metadata.checkLive(issuer, file), /could not be read/);
});

test('the domain file is written for the recorded issuer only', (t) => {
  const records = path.join(folder(t), 'deployments.json');
  const none = script('metadata.mjs', ['mainnet'], { XFN_XRPL_RECORDS: records });
  assert.match(none.stderr, /not recorded on mainnet/);
  assert.match(script('metadata.mjs', ['testnet'], { XFN_XRPL_RECORDS: records }).stderr, /Usage/);
  assert.match(script('metadata.mjs', ['mainnet', '--other'], { XFN_XRPL_RECORDS: records }).stderr, /Usage/);
});

test('each script explains itself', () => {
  for (const name of ['deploy.mjs', 'handover.mjs', 'verify.mjs']) {
    const help = script(name, ['--help']);
    assert.equal(help.status, 0, help.stderr);
    assert.match(help.stdout, new RegExp(`node deploy/${name}`));
  }
  assert.equal(script('verify.mjs', ['testnet', '--supply', 'x']).status, 1);
  assert.equal(script('verify.mjs', ['nowhere']).status, 1);
});
