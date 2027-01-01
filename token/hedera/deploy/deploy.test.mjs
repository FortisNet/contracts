// Tests of the scripts in this folder: the checks of deploy.mjs on their own, then whole deployments against Anvil
// with the test suite's mock of the token service, followed by verify.mjs, renewal.mjs and token-admin.mjs on what
// was deployed. The mirror node is a small fake, in the format the public one uses. What the scripts send as native
// Hedera transactions cannot run here; integration/live.mjs sends those to a real node.
// Run `forge build` first, then `npm test`.
import assert from 'node:assert/strict';
import child from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { PrivateKey } from '@hiero-ledger/sdk';
import { SigningKey, Wallet } from 'ethers';
import { contractKeyNumber, creationHbar, readOptions, sameCode, tokenChecks } from './deploy.mjs';
import { inYears, renewalHbar, yearsCovered } from './renewal.mjs';
import { describeAccount, makeWallet, readWallet } from './wallet.mjs';

const PROJECT = path.resolve(import.meta.dirname, '..');
const ADMIN = `0x${'ad'.repeat(20)}`;
const V = (n) => `0x${String(n).repeat(40)}`;
const BRIDGE = ['bridge', 'local', '--admin', ADMIN, '--remote-chain', '1', '--validators-a', `${V(1)},${V(2)},${V(3)}`,
  '--quorum-a', '2', '--validators-b', `${V(4)},${V(5)}`, '--quorum-b', '2'];
const PARTY = (address) => `0x${address.slice(2).padStart(64, '0')}`;
const contractKey = (hex) => ({ _type: 'ProtobufEncoded', key: hex });
const CONTROLLER_KEY = contractKey('0a0318e907'); // contract 0.0.1001
const goodToken = () => ({
  token_id: '0.0.1002', name: 'FortisNet Token', symbol: 'XFN', decimals: '6', supply_type: 'FINITE',
  max_supply: '2000000000000000', total_supply: '0', treasury_account_id: '0.0.1001', deleted: false,
  admin_key: null, kyc_key: null, freeze_key: null, wipe_key: null, pause_key: null, metadata_key: null,
  supply_key: CONTROLLER_KEY, fee_schedule_key: null, custom_fees: { fixed_fees: [], fractional_fees: [] },
  memo: 'https://token.fortisnet.io/hedera', auto_renew_account: '0.0.1001', expiry_timestamp: 1806537600000000000,
});

test('decodes contract keys exactly as the public mirror node reports them', () => {
  assert.equal(contractKeyNumber(contractKey('0a0418979b56')), 1412503n); // HBARX on mainnet
  assert.equal(contractKeyNumber(CONTROLLER_KEY), 1001n);
  for (const key of [null, { _type: 'ED25519', key: 'ab'.repeat(32) }, contractKey(''), contractKey('0a0318e9'),
    contractKey('0a0318e98f'), contractKey('420318e907'), contractKey('0a0318e90700')]) {
    assert.equal(contractKeyNumber(key), null);
  }
});

test('accepts only a token whose permanent settings are all right', () => {
  const failed = (change, adminKey = '0x') => tokenChecks({ ...goodToken(), ...change }, '0.0.1001', adminKey).filter(([, ok]) => !ok).length;
  assert.equal(failed({}), 0);
  const other = contractKey('0a0318ea07');
  for (const change of [{ symbol: 'XFM' }, { decimals: '8' }, { supply_type: 'INFINITE' }, { max_supply: '0' },
    { admin_key: CONTROLLER_KEY }, { freeze_key: other }, { wipe_key: other }, { pause_key: other }, { kyc_key: other },
    { metadata_key: other }, { supply_key: other }, { supply_key: null }, { fee_schedule_key: other },
    { fee_schedule_key: CONTROLLER_KEY }, { custom_fees: { fixed_fees: [], fractional_fees: [{ amount: { numerator: 1 } }] } },
    { memo: 'https://fortisnet.io' }, { treasury_account_id: '0.0.5' }, { deleted: true }, { metadata_key: undefined }]) {
    assert.equal(failed(change), 1, JSON.stringify(change));
  }
});

test('checks the admin key the token was created with, or leaves it to the reader', () => {
  const failed = (change, adminKey) => tokenChecks({ ...goodToken(), ...change }, '0.0.1001', adminKey).filter(([, ok]) => !ok).length;
  const key = `0x02${'ab'.repeat(32)}`;
  const held = { admin_key: { _type: 'ECDSA_SECP256K1', key: `02${'AB'.repeat(32)}` } };
  assert.equal(failed(held, key), 0);
  for (const change of [{}, { admin_key: { _type: 'ECDSA_SECP256K1', key: `03${'ab'.repeat(32)}` } },
    { admin_key: { _type: 'ED25519', key: 'ab'.repeat(32) } }, { admin_key: CONTROLLER_KEY }]) {
    assert.equal(failed(change, key), 1, JSON.stringify(change));
  }
  // Created without one: any admin key is wrong.
  assert.equal(failed(held, '0x'), 1);
  // Later the key may have been moved or removed, so a check that is not given one says nothing about it.
  assert.equal(failed(held, undefined), 0);
  assert.equal(failed({}, undefined), 0);
  assert.equal(tokenChecks(goodToken(), '0.0.1001').length + 1, tokenChecks(goodToken(), '0.0.1001', '0x').length);
});

test('compares code byte for byte, except immutable values', () => {
  const artifact = { deployedBytecode: { object: '0x6000000060', immutableReferences: { 7: [{ start: 1, length: 2 }] } } };
  assert.ok(sameCode('0x60aabb0060', artifact));
  for (const code of ['0x', '0x60aabb0160', '0x60aabb00', '0x60aabb006000']) assert.ok(!sameCode(code, artifact));
});

test('works out the HBAR that renewals need', () => {
  const rate = { cent_equivalent: 130833, hbar_equivalent: 30000 }; // 4.36 cents for 1 HBAR
  // Two fees of 2.6 cents every 90 days are 21.09 cents a year.
  assert.equal(renewalHbar(20, rate), 97);
  assert.equal(renewalHbar(100, rate), 484);
  assert.equal(Math.floor(yearsCovered(97n * 10n ** 18n, rate)), 20);
  assert.equal(yearsCovered(0n, rate), 0);
  assert.deepEqual([0, 0.9, 1, 1.9, 20.05].map(inYears), ['less than a year', 'less than a year', 'about 1 year', 'about 1 year', 'about 20 years']);
  assert.throws(() => renewalHbar(20, { cent_equivalent: 0, hbar_equivalent: 30000 }), /exchange rate/);
});

test('the contracts fit under the size limit, with room to spare', () => {
  // A contract of more than 24,576 bytes cannot be deployed. The bridge is close, so a change that takes it
  // within 1,024 bytes of the limit fails here, while there is still room to decide what to move out.
  for (const name of ['FortisNetTokenController', 'InterledgerBridgeHedera']) {
    const code = JSON.parse(fs.readFileSync(path.join(PROJECT, 'out', `${name}.sol`, `${name}.json`), 'utf8')).deployedBytecode.object;
    const size = (code.length - 2) / 2;
    assert.ok(size <= 24_576 - 1_024, `${name} is ${size} bytes, ${24_576 - size} under the limit`);
  }
});

test('sends twice the creation fee at the current rate', () => {
  assert.equal(creationHbar({ cent_equivalent: 133767, hbar_equivalent: 30000 }), 54);
  assert.throws(() => creationHbar({ cent_equivalent: 0, hbar_equivalent: 30000 }));
});

test('refuses unsafe or unclear input', () => {
  const controller = ['controller', 'testnet', '--admin', ADMIN, '--token-admin-key', 'none'];
  const nobody = () => undefined;
  const own = () => ({ key: `0x${'11'.repeat(32)}`, address: V(3) });
  assert.equal(readOptions(controller, nobody).genesisUnits, 10_000_000_000_000n);
  assert.equal(readOptions([...controller, '--genesis', '0'], nobody).genesisUnits, 0n);
  // Without --admin the account of .env administers, and it pays unless a keystore is named.
  assert.equal(readOptions(['controller', 'testnet'], own).admin, V(3));
  assert.equal(readOptions(['controller', 'testnet', '--broadcast'], own).wallet.address, V(3));
  assert.equal(readOptions([...controller, '--broadcast'], own).deployer, V(3));
  assert.equal(readOptions([...controller, '--broadcast', '--account', 'a'], own).wallet, undefined);
  assert.equal(readOptions(['controller', 'testnet', '--broadcast', '--account', 'a', '--token-admin-key', 'none'], own).admin, V(3));
  // The token's admin key is the deployer's own public key: the account of .env gives it, a keystore has to name it.
  const ownKey = SigningKey.computePublicKey(`0x${'11'.repeat(32)}`, true);
  assert.equal(readOptions(['controller', 'testnet'], own).tokenAdminKey, ownKey);
  assert.equal(readOptions(['controller', 'testnet', '--token-admin-key', ownKey.toUpperCase().replace('0X', '0x')], own).tokenAdminKey, ownKey);
  assert.equal(readOptions(['controller', 'testnet', '--token-admin-key', 'none'], own).tokenAdminKey, '0x');
  assert.equal(readOptions([...controller.slice(0, 4), '--account', 'a', '--token-admin-key', ownKey], nobody).tokenAdminKey, ownKey);
  for (const argv of [['controller', 'testnet', '--admin', ADMIN], ['controller', 'testnet', '--admin', ADMIN, '--account', 'a'],
    ['controller', 'testnet', '--token-admin-key', `0x02${'ab'.repeat(32)}`], ['controller', 'testnet', '--token-admin-key', `0x04${'ab'.repeat(32)}`],
    ['controller', 'testnet', '--token-admin-key', '0x02ab'], ['controller', 'testnet', '--token-admin-key', '']]) {
    assert.throws(() => readOptions(argv, argv.includes('--admin') ? nobody : own), /token-admin-key|admin key/, argv.join(' '));
  }
  const replace = (from, to) => BRIDGE.map((value) => (value === from ? to : value));
  assert.match(readOptions(BRIDGE, nobody).predecessor, /^0x0{64}$/);
  assert.equal(readOptions([...BRIDGE, '--predecessor', PARTY(V(8)), '--predecessor-counterpart', `0x${'9'.repeat(64)}`], nobody).predecessor,
    PARTY(V(8)));
  for (const argv of [[], ['controller'], ['controller', 'testnet'], ['controller', 'toString', '--admin', ADMIN],
    ['controller', 'testnet', '--admin', V(0)], [...controller, '--genesis', '2000000001'], [...controller, '--genesis', '1.5'],
    [...controller, '--broadcast'], [...controller, '--broadcast', '--account', '../key'],
    [...controller, '--check', V(1), '--broadcast', '--account', 'a'], [...controller, '--private-key', 'x'],
    [...controller, '--broadcast', '--account', 'a', '--keystore', 'b'], [...controller, '--allow-eoa-admin'],
    replace('1', '298'), replace(`${V(4)},${V(5)}`, `${V(4)},${V(1)}`), BRIDGE.slice(0, -2), [...BRIDGE.slice(0, -1), '3'],
    [...BRIDGE, '--predecessor', PARTY(V(8))], [...BRIDGE, '--predecessor-counterpart', PARTY(V(9))],
    [...BRIDGE, '--predecessor', V(8), '--predecessor-counterpart', PARTY(V(9))],
    [...BRIDGE, '--predecessor', PARTY(V(0)), '--predecessor-counterpart', PARTY(V(9))],
    [...BRIDGE, '--predecessor', `0x${'8'.repeat(64)}`, '--predecessor-counterpart', PARTY(V(9))]]) {
    assert.throws(() => readOptions(argv, nobody), undefined, argv.join(' '));
  }
});

test('the wallet script writes an account once, for its owner alone', () => {
  const file = path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'xfn-wallet-')), '.env');
  assert.equal(readWallet(file), undefined);
  const made = makeWallet(file);
  assert.match(made, /^0x[0-9a-fA-F]{40}$/);
  assert.equal(readWallet(file).address, made);
  assert.equal(fs.statSync(file).mode & 0o777, 0o600);
  const before = fs.readFileSync(file, 'utf8');
  assert.equal(before.match(/^XFN_DEPLOYER_MNEMONIC="(.*)"$/m)[1].split(' ').length, 24);
  assert.throws(() => makeWallet(file), /exists already/);
  assert.equal(fs.readFileSync(file, 'utf8'), before);
  // A key and words that are not the same account are refused, so the file cannot mislead.
  fs.writeFileSync(file, before.replace(/^XFN_DEPLOYER_KEY=.*$/m, `XFN_DEPLOYER_KEY=0x${'11'.repeat(32)}`));
  assert.throws(() => readWallet(file), /different accounts/);
  fs.rmSync(path.dirname(file), { recursive: true });
});

test('the wallet script says whether the account exists, and whether it is the account of the key', () => {
  const wallet = { key: `0x${'11'.repeat(32)}`, address: new Wallet(`0x${'11'.repeat(32)}`).address };
  const key = SigningKey.computePublicKey(wallet.key, true).slice(2);
  const found = { id: '0.0.1234', evmAddress: wallet.address.toLowerCase(), tinybars: 2_000_000_001n, keyType: 'ECDSA_SECP256K1', key };
  assert.deepEqual(describeAccount(wallet, null), { ok: false, lines: [describeAccount(wallet, null).lines[0]] });
  assert.match(describeAccount(wallet, null).lines[0], /No account yet/);
  const good = describeAccount(wallet, found);
  assert.equal(good.ok, true);
  assert.deepEqual(good.lines.slice(0, 2), ['Account ID   0.0.1234', 'Holds        20.00000001 HBAR']);
  // Made by a transfer of HBAR and not used yet: the network has no key for it so far.
  const fresh = describeAccount(wallet, { ...found, keyType: null, key: null });
  assert.equal(fresh.ok, true);
  assert.match(fresh.lines[2], /none on record yet/);
  for (const other of [{ evmAddress: ADMIN }, { keyType: 'ED25519' }, { key: `02${'22'.repeat(32)}` }]) {
    const bad = describeAccount(wallet, { ...found, ...other });
    assert.equal(bad.ok, false);
    assert.match(bad.lines.at(-1), /^FAIL .*Do not deploy with it/);
  }
});

// ---------------------------------------------------------------- whole deployments

const freePort = () => new Promise((resolve) => {
  const server = net.createServer().listen(0, '127.0.0.1', () => {
    const { port } = server.address();
    server.close(() => resolve(port));
  });
});

test('deploys, checks and records both contracts', { timeout: 180_000 }, async (t) => {
  const work = fs.mkdtempSync(path.join(os.tmpdir(), 'xfn-deploy-'));
  const port = await freePort();
  const anvil = child.spawn('anvil', ['--chain-id', '298', '--port', String(port), '--silent'], { stdio: 'ignore' });
  const state = { token: goodToken(), adminAddress: ADMIN, associated: true, controllerKey: CONTROLLER_KEY };
  const mirror = http.createServer((request, response) => {
    const route = request.url.replace('/api/v1/', '');
    let body;
    if (route === 'network/exchangerate') body = { current_rate: { cent_equivalent: 133767, hbar_equivalent: 30000 } };
    else if (/^accounts\/[\d.]+\/tokens/.test(route)) body = { tokens: state.associated ? [{ token_id: '0.0.1002' }] : [] };
    else if (route.startsWith('accounts/')) body = { evm_address: state.adminAddress, deleted: false };
    else if (route.startsWith('tokens/')) body = state.token;
    else if (route === `contracts/${state.bridge}`) body = { contract_id: '0.0.1003', admin_key: contractKey('0a0318eb07') };
    else if (route.startsWith('contracts/')) body = { contract_id: '0.0.1001', admin_key: state.controllerKey };
    response.writeHead(body ? 200 : 404).end(JSON.stringify(body ?? {}));
  });
  t.after(() => { anvil.kill(); mirror.close(); fs.rmSync(work, { recursive: true, force: true }); });
  await new Promise((resolve) => { mirror.listen(0, '127.0.0.1', resolve); });

  const rpcUrl = `http://127.0.0.1:${port}`;
  const rpc = async (method, ...params) => (await (await fetch(rpcUrl, {
    method: 'POST', headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ jsonrpc: '2.0', id: 1, method, params }),
  })).json()).result;
  for (let i = 0; ; i++) {
    try { await rpc('eth_chainId'); break; } catch (error) { if (i > 50) throw error; }
    await new Promise((resolve) => { setTimeout(resolve, 200); });
  }
  const mock = JSON.parse(fs.readFileSync(path.join(PROJECT, 'out/HtsMock.sol/HtsMock.json'), 'utf8'));
  await rpc('anvil_setCode', '0x0000000000000000000000000000000000000167', mock.deployedBytecode.object);

  // A throwaway encrypted signer.
  const password = path.join(work, 'password');
  fs.writeFileSync(password, 'test');
  child.execFileSync('cast', ['wallet', 'new', work, '--unsafe-password', 'test'], { stdio: 'ignore' });
  const keystore = path.join(work, fs.readdirSync(work).find((name) => name !== 'password'));
  const deployer = child.execFileSync('cast', ['wallet', 'address', '--keystore', keystore, '--password-file', password],
    { encoding: 'utf8' }).trim();
  await rpc('anvil_setBalance', deployer, `0x${(10n ** 21n).toString(16)}`);

  const records = path.join(work, 'deployments.json');
  const envFile = path.join(work, '.env');
  const saved = () => JSON.parse(fs.readFileSync(records, 'utf8')).local;
  const run = (...args) => new Promise((resolve) => {
    child.execFile(process.execPath, [path.join(PROJECT, 'deploy/deploy.mjs'), ...args, '--records', records], {
      // No account of this machine's own deploy/.env may reach a test.
      env: { ...process.env, HEDERA_RPC_URL: rpcUrl, HEDERA_MIRROR_URL: `http://127.0.0.1:${mirror.address().port}`, XFN_DEPLOY_ENV: envFile },
    }, (error, stdout, stderr) => resolve({ code: error ? error.code : 0, output: stdout + stderr }));
  });
  const sign = ['--broadcast', '--keystore', keystore, '--password-file', password];
  const controller = ['controller', 'local', '--admin', ADMIN, '--token-admin-key', 'none'];
  const expect = (result, code, pattern) => {
    assert.equal(result.code, code, result.output);
    assert.match(result.output, pattern);
  };

  // A plan sends nothing and records nothing.
  expect(await run(...controller, '--deployer', deployer), 0, /10,000,000 XFN[^]*Nothing was sent/);
  assert.equal(await rpc('eth_blockNumber'), '0x0');
  assert.ok(!fs.existsSync(records));
  expect(await run(...controller, '--deployer', V(9)), 1, /needs .* HBAR and has 0\.00/);

  // Preflight refusals.
  state.adminAddress = V(7);
  expect(await run(...controller, ...sign), 1, /own EVM address, 0x7777/);
  state.adminAddress = ADMIN;
  expect(await run(...BRIDGE, ...sign), 1, /controller first/);
  assert.equal(await rpc('eth_blockNumber'), '0x0');

  // A token that is not what was intended is reported and never recorded as checked.
  state.token.supply_key = contractKey('0a0318ea07');
  expect(await run(...controller, ...sign), 1, /FAIL the supply key is the controller's alone[^]*Do not use it/);
  state.token = { ...goodToken(), fee_schedule_key: CONTROLLER_KEY };
  expect(await run(...controller, '--check', saved().controller.address), 1, /FAIL no transfer fee, and no key that could add one/);
  state.token.supply_key = contractKey('0a0318ea07');
  assert.equal(saved().controller.status, 'unchecked');
  expect(await run(...controller, ...sign), 1, /already has a controller/);
  assert.equal(await rpc('eth_blockNumber'), '0x1');

  // The same contract passes once the mirror node reports the right key.
  state.token = goodToken();
  const { address } = saved().controller;
  expect(await run(...controller, '--check', address), 0, /genesis supply is the intended amount[^]*mintGenesis/);
  assert.equal(saved().controller.status, 'checked');
  assert.match(saved().controller.txHash, /^0x[0-9a-f]{64}$/);
  expect(await run(...controller, '--genesis', '1', '--check', address), 1, /FAIL genesis supply/);
  expect(await run('controller', 'local', '--admin', V(8), '--check', address), 1, /own EVM address/);

  // A failed send leaves a pending record, which blocks another attempt.
  await rpc('anvil_setBalance', deployer, '0x0');
  expect(await run(...controller, ...sign, '--replace'), 1, /may still have gone through/);
  assert.equal(saved().controller.status, 'pending');
  assert.equal(saved().previous[0].address, address);
  expect(await run(...controller, ...sign), 1, /earlier controller deployment may have gone through/);
  await rpc('anvil_setBalance', deployer, `0x${(10n ** 21n).toString(16)}`);
  expect(await run(...controller, '--check', address), 0, /Done/);

  // The bridge.
  state.associated = false;
  expect(await run(...BRIDGE, ...sign), 1, /FAIL bridge is associated/);
  state.associated = true;
  const bridge = saved().bridge.address;
  state.bridge = bridge;
  expect(await run(...BRIDGE, '--check', bridge), 0, /ok {3}validator groups are the intended ones[^]*setCounterpart/);
  assert.equal(saved().bridge.controller, address);
  const swapped = BRIDGE.map((value) => (value === `${V(4)},${V(5)}` ? `${V(4)},${V(6)}` : value));
  expect(await run(...swapped, '--check', bridge), 1, /FAIL validator groups/);
  expect(await run(...BRIDGE, '--controller', bridge, '--replace'), 1, /FAIL the supply key is the controller's alone/);

  // A bridge that replaces the first one.
  const replacing = [...BRIDGE, '--predecessor', PARTY(bridge), '--predecessor-counterpart', PARTY(V(9))];
  expect(await run(...replacing, '--check', bridge), 1, /FAIL bridge replaces the intended one/);
  expect(await run(...replacing, ...sign), 1, /already has a bridge/);
  expect(await run(...replacing, ...sign, '--replace'), 0, /replaces .*, permanent[^]*ok {3}bridge replaces the intended one/);
  const second = saved().bridge.address;
  state.bridge = second;
  assert.notEqual(second, bridge);
  expect(await run(...replacing, '--check', second), 0, /ok {3}bridge replaces the intended one/);
  assert.equal(saved().bridge.predecessor, PARTY(bridge).toLowerCase());
  expect(await run(...BRIDGE, '--check', second), 1, /FAIL bridge replaces no other/);

  // Someone holding a key to the controller could delete it, and minting with it.
  state.controllerKey = { _type: 'ED25519', key: 'ab'.repeat(32) };
  expect(await run(...controller, '--check', address), 1, /FAIL nobody holds a key to the controller/);
  state.controllerKey = CONTROLLER_KEY;

  // With the account of .env: it pays, administers, is associated with the token and receives the genesis supply.
  const own = makeWallet(envFile);
  state.adminAddress = own;
  // Its token has an admin key: the key of .env, which is what the network would report.
  const ownKey = SigningKey.computePublicKey(readWallet(envFile).key, true).slice(2);
  state.token.admin_key = { _type: 'ECDSA_SECP256K1', key: ownKey };
  expect(await run('controller', 'local', '--replace'), 1, new RegExp(`pays +${own}[^]*the account that pays[^]*needs .* HBAR and has 0\\.00`));
  expect(await run('controller', 'local', '--broadcast', '--replace'), 1, /needs .* HBAR and has 0\.00/);
  await rpc('anvil_setBalance', own, `0x${(10n ** 21n).toString(16)}`);
  expect(await run('controller', 'local', '--replace'), 0, /Nothing was sent/);
  expect(await run('controller', 'local', '--replace'), 0, new RegExp(`token admin key +0x${ownKey}, the deployer's`));
  expect(await run('controller', 'local', '--broadcast', '--replace'), 0,
    /ok {3}the admin key is the deployer's[^]*Minted 10,000,000 XFN to the administrator[^]*Hand the administration over[^]*token-admin\.mjs metadata local[^]*token-admin\.mjs handover local[^]*token-admin\.mjs remove local/);
  const third = saved().controller;
  assert.notEqual(third.address, address);
  assert.equal(third.admin, own);
  for (const name of ['txHash', 'associateTransaction', 'genesisTransaction']) assert.match(third[name], /^0x[0-9a-f]{64}$/, name);
  assert.equal(BigInt(child.execFileSync('cast', ['call', third.address, 'pendingGenesisSupply()(uint256)', '--rpc-url', rpcUrl], { encoding: 'utf8' }).trim().split(' ')[0]), 0n);

  // Anyone can check it afterwards, without a key.
  state.token.total_supply = '10000000000000';
  const verify = (file = records, ...more) => new Promise((resolve) => {
    child.execFile(process.execPath, [path.join(PROJECT, 'deploy/verify.mjs'), 'local', '--records', file, ...more], {
      env: { PATH: process.env.PATH, HOME: process.env.HOME, HEDERA_RPC_URL: rpcUrl, HEDERA_MIRROR_URL: `http://127.0.0.1:${mirror.address().port}` },
    }, (error, stdout, stderr) => resolve({ code: error ? error.code : 0, output: stdout + stderr }));
  });
  expect(await verify(), 0, /ok {3}the genesis supply was minted[^]*as at deployment[^]*none appointed: nobody can mint[^]*In existence +10000000 XFN[^]*Token expires +2027-04-01/);

  // The token's admin key is shown with what it can do, and so is a metadata field that is still empty.
  expect(await verify(), 0, new RegExp(`Token admin key +one ECDSA key: ${ownKey}[^]*replace the supply key[^]*Metadata field +not set[^]*`
    + 'WARNING {2}One key alone can change the token[^]*WARNING {2}The metadata field is not set'));
  expect(await verify(records, '--token-admin', ownKey), 0, /ok {3}the token's admin key is the expected one/);
  expect(await verify(records, '--token-admin', 'none'), 1, /FAIL the token has no admin key/);
  expect(await verify(records, '--token-admin', 'nobody'), 1, /a key in hex/);
  // token-admin.mjs plans each change of the admin key and sends nothing unless told to. What it sends are native
  // Hedera transactions, which the local chain does not have: integration/live.mjs sends those to a real node.
  const tokenAdmin = (...args) => new Promise((resolve) => {
    child.execFile(process.execPath, [path.join(PROJECT, 'deploy/token-admin.mjs'), ...args, '--records', records], {
      env: { PATH: process.env.PATH, HOME: process.env.HOME, HEDERA_RPC_URL: rpcUrl, HEDERA_MIRROR_URL: `http://127.0.0.1:${mirror.address().port}`, XFN_DEPLOY_ENV: envFile },
    }, (error, stdout, stderr) => resolve({ code: error ? error.code : 0, output: stdout + stderr }));
  });
  const members = [PrivateKey.generateED25519(), PrivateKey.generateED25519(), PrivateKey.generateECDSA()].map((key) => key.publicKey.toStringDer());
  expect(await tokenAdmin('status', 'local'), 0, new RegExp(`Admin key +one ECDSA key: ${ownKey}[^]*Metadata field +not set[^]*Memo +https://token\\.fortisnet\\.io/hedera`));
  expect(await tokenAdmin('metadata', 'local'), 0, /Plan: set the metadata field to https:\/\/token\.fortisnet\.io\/hedera[^]*Nothing was sent/);
  expect(await tokenAdmin('metadata', 'local', '--broadcast'), 1, /need testnet or mainnet/);
  expect(await tokenAdmin('handover', 'local', '--keys', members.join(','), '--threshold', '2'), 0,
    new RegExp(`Plan: move the admin key to 2 of these 3 keys:[^]*${members[2]}[^]*Nothing was sent`));
  expect(await tokenAdmin('handover', 'local', '--keys', members.join(','), '--threshold', '2', '--broadcast'), 1, /need testnet or mainnet/);
  for (const [keys, threshold, why] of [[members.join(','), '1', /--threshold is from 2 to 3/], [members.join(','), '4', /--threshold is from 2 to 3/],
    [members[0], '2', /two or more different/], [`${members[0]},${members[0]}`, '2', /two or more different/],
    [`${members[0]},nonsense`, '2', /Not a Hedera public key/], ['', '2', /two or more different/]]) {
    expect(await tokenAdmin('handover', 'local', '--keys', keys, '--threshold', threshold), 1, why);
  }
  expect(await tokenAdmin('remove', 'local'), 0, /Plan: remove the admin key for good[^]*no key can be set again[^]*Nothing was sent/);
  expect(await tokenAdmin('sign', 'local', '0.0.77'), 1, /XFN_SIGNER_KEY/);
  for (const args of [[], ['status'], ['status', 'nowhere'], ['erase', 'local'], ['sign', 'local'], ['status', 'local', '0.0.77']]) {
    expect(await tokenAdmin(...args), 1, /Usage: token-admin\.mjs/);
  }

  state.token.metadata = Buffer.from('https://example.org/other').toString('base64');
  expect(await verify(), 1, /FAIL the metadata field is empty or links to the metadata/);
  state.token.metadata = Buffer.from('https://token.fortisnet.io/hedera').toString('base64');
  // Moved to a multisig, and then removed: from then on nobody can change the token.
  state.token.admin_key = contractKey('32080a0208021202'.padEnd(80, 'a'));
  const moved = await verify(records, '--token-admin', ownKey);
  expect(moved, 1, /Token admin key +several keys[^]*Metadata field +https:\/\/token\.fortisnet\.io\/hedera[^]*FAIL|FAIL the token's admin key is the expected one/);
  assert.doesNotMatch(moved.output, /One key alone|metadata field is not set/);
  expect(await tokenAdmin('metadata', 'local'), 0, /The metadata field is set already/);
  expect(await tokenAdmin('status', 'local'), 0, /Admin key +several keys \(a list or threshold key\)/);
  state.token.metadata = '';
  expect(await tokenAdmin('metadata', 'local'), 1, /no longer a single key/);
  state.token.metadata = Buffer.from('https://token.fortisnet.io/hedera').toString('base64');
  state.token.admin_key = null;
  expect(await tokenAdmin('remove', 'local'), 1, /Admin key +none: nobody can change the token[^]*has no admin key/);
  const removed = await verify(records, '--token-admin', 'none');
  expect(removed, 0, /ok {3}the token has no admin key: nobody can change it[^]*Token admin key +none: nobody can change the token/);
  assert.doesNotMatch(removed.output, /replace the supply key/);

  // It is for any day of the token's life: what bridges minted and holders burned since is no fault.
  state.token.total_supply = '10499999000000';
  expect(await verify(), 0, /ok {3}no more XFN exists than the cap[^]*In existence +10499999 XFN/);
  // Who governs and which bridge mints are shown, and compared only with what the caller expects.
  expect(await verify(records, '--admin', own, '--bridge', 'none'), 0, /ok {3}the administrator is 0x[^]*ok {3}no bridge can mint/);
  expect(await verify(records, '--admin', ADMIN), 1, /FAIL the administrator is 0xad/);
  expect(await verify(records, '--bridge', V(7)), 1, /FAIL the bridge is 0x7777/);
  expect(await verify(records, '--bridge', 'nobody'), 1, /EVM address or "none"/);
  const asData = await verify(records, '--json', '--bridge', 'none');
  const data = JSON.parse(asData.output);
  assert.equal(asData.code, 0);
  assert.equal(data.ok, true);
  assert.ok(data.checks.length > 12 && data.checks.every((check) => check.passed));
  assert.deepEqual(
    [data.state.administrator.toLowerCase(), data.state.bridge, data.state.bridgePaused, data.state.bridgeFeeBps, data.state.genesisMinted, data.state.totalSupply],
    [own.toLowerCase(), null, false, 0, true, '10499999000000'],
  );
  // What can never change is still checked: more than the cap, or another account paying for the renewal.
  state.token.total_supply = '2000000000000001';
  expect(await verify(), 1, /FAIL no more XFN exists than the cap/);
  state.token.total_supply = '10000000000000';
  state.token.auto_renew_account = '0.0.5';
  expect(await verify(), 1, /FAIL the controller pays for the token's renewal/);
  state.token.auto_renew_account = '0.0.1001';

  // The controller pays for renewals. Too little HBAR is a warning, not a failure, and renewal.mjs says what is missing.
  const renewal = (...args) => new Promise((resolve) => {
    child.execFile(process.execPath, [path.join(PROJECT, 'deploy/renewal.mjs'), ...args, '--records', records], {
      env: { PATH: process.env.PATH, HOME: process.env.HOME, HEDERA_RPC_URL: rpcUrl, HEDERA_MIRROR_URL: `http://127.0.0.1:${mirror.address().port}` },
    }, (error, stdout, stderr) => resolve({ code: error ? error.code : 0, output: stdout + stderr }));
  });
  await rpc('anvil_setBalance', third.address, `0x${(10n * 10n ** 18n).toString(16)}`);
  expect(await verify(), 0, /Controller HBAR +10\.00, about 2 years of renewals[^]*WARNING {2}The controller holds under 5 years/);
  expect(await renewal('local'), 0, /Holds +10\.00 HBAR, about 2 years[^]*20 +years need +95 HBAR[^]*To send +85 HBAR[^]*Nothing was sent/);
  expect(await renewal('local', '--years', '100'), 0, /100 years need +473 HBAR[^]*To send +463 HBAR/);
  expect(await renewal('local', '--broadcast'), 1, /needs testnet or mainnet/);
  expect(await renewal('local', '--years', '0'), 1, /whole number/);
  await rpc('anvil_setBalance', third.address, `0x${(95n * 10n ** 18n).toString(16)}`);
  expect(await renewal('local', '--broadcast'), 0, /To send +nothing: it holds enough/);
  const enough = await verify();
  expect(enough, 0, /Controller HBAR +95\.00, about 20 years of renewals/);
  assert.doesNotMatch(enough.output, /WARNING/);
  assert.equal(JSON.parse((await verify(records, '--json')).output).state.tokenAdminKey, null);
  state.token.fee_schedule_key = CONTROLLER_KEY;
  expect(await verify(), 1, /FAIL no transfer fee[^]*not what the repository describes/);
});
