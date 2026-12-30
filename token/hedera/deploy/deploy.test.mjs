// Tests of deploy.mjs: its checks on their own, and whole deployments against Anvil with the test suite's mock
// of the token service. The mirror node is a small fake, in the format the public one uses.
// Run `forge build` first, then `node --test deploy/`.
import assert from 'node:assert/strict';
import child from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { contractKeyNumber, creationHbar, readOptions, sameCode, tokenChecks } from './deploy.mjs';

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
  supply_key: CONTROLLER_KEY, fee_schedule_key: CONTROLLER_KEY,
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
  const failed = (change) => tokenChecks({ ...goodToken(), ...change }, '0.0.1001').filter(([, ok]) => !ok).length;
  assert.equal(failed({}), 0);
  const other = contractKey('0a0318ea07');
  for (const change of [{ symbol: 'XFM' }, { decimals: '8' }, { supply_type: 'INFINITE' }, { max_supply: '0' },
    { admin_key: CONTROLLER_KEY }, { freeze_key: other }, { wipe_key: other }, { pause_key: other }, { kyc_key: other },
    { metadata_key: other }, { supply_key: other }, { supply_key: null }, { fee_schedule_key: other },
    { treasury_account_id: '0.0.5' }, { deleted: true }, { metadata_key: undefined }]) {
    assert.equal(failed(change), 1, JSON.stringify(change));
  }
});

test('compares code byte for byte, except immutable values', () => {
  const artifact = { deployedBytecode: { object: '0x6000000060', immutableReferences: { 7: [{ start: 1, length: 2 }] } } };
  assert.ok(sameCode('0x60aabb0060', artifact));
  for (const code of ['0x', '0x60aabb0160', '0x60aabb00', '0x60aabb006000']) assert.ok(!sameCode(code, artifact));
});

test('sends twice the creation fee at the current rate', () => {
  assert.equal(creationHbar({ cent_equivalent: 133767, hbar_equivalent: 30000 }), 54);
  assert.throws(() => creationHbar({ cent_equivalent: 0, hbar_equivalent: 30000 }));
});

test('refuses unsafe or unclear input', () => {
  const controller = ['controller', 'testnet', '--admin', ADMIN];
  assert.equal(readOptions(controller).genesisUnits, 10_000_000_000_000n);
  assert.equal(readOptions([...controller, '--genesis', '0']).genesisUnits, 0n);
  const replace = (from, to) => BRIDGE.map((value) => (value === from ? to : value));
  assert.match(readOptions(BRIDGE).predecessor, /^0x0{64}$/);
  assert.equal(readOptions([...BRIDGE, '--predecessor', PARTY(V(8)), '--predecessor-counterpart', `0x${'9'.repeat(64)}`]).predecessor,
    PARTY(V(8)));
  for (const argv of [[], ['controller'], ['controller', 'testnet'], ['controller', 'toString', '--admin', ADMIN],
    ['controller', 'testnet', '--admin', V(0)], [...controller, '--genesis', '2000000001'], [...controller, '--genesis', '1.5'],
    [...controller, '--broadcast'], [...controller, '--broadcast', '--account', '../key'],
    [...controller, '--check', V(1), '--broadcast', '--account', 'a'], [...controller, '--private-key', 'x'],
    replace('1', '298'), replace(`${V(4)},${V(5)}`, `${V(4)},${V(1)}`), BRIDGE.slice(0, -2), [...BRIDGE.slice(0, -1), '3'],
    [...BRIDGE, '--predecessor', PARTY(V(8))], [...BRIDGE, '--predecessor-counterpart', PARTY(V(9))],
    [...BRIDGE, '--predecessor', V(8), '--predecessor-counterpart', PARTY(V(9))],
    [...BRIDGE, '--predecessor', PARTY(V(0)), '--predecessor-counterpart', PARTY(V(9))],
    [...BRIDGE, '--predecessor', `0x${'8'.repeat(64)}`, '--predecessor-counterpart', PARTY(V(9))]]) {
    assert.throws(() => readOptions(argv), undefined, argv.join(' '));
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
  const saved = () => JSON.parse(fs.readFileSync(records, 'utf8')).local;
  const run = (...args) => new Promise((resolve) => {
    child.execFile(process.execPath, [path.join(PROJECT, 'deploy/deploy.mjs'), ...args, '--records', records], {
      env: { ...process.env, HEDERA_RPC_URL: rpcUrl, HEDERA_MIRROR_URL: `http://127.0.0.1:${mirror.address().port}` },
    }, (error, stdout, stderr) => resolve({ code: error ? error.code : 0, output: stdout + stderr }));
  });
  const sign = ['--broadcast', '--keystore', keystore, '--password-file', password];
  const controller = ['controller', 'local', '--admin', ADMIN];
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
  expect(await run(...controller, ...sign), 1, /FAIL only the controller can change the supply[^]*Do not use it/);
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
  expect(await run(...BRIDGE, '--controller', bridge, '--replace'), 1, /FAIL only the controller can change the supply/);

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
});
