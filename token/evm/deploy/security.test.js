'use strict';

const assert = require('node:assert/strict');
const child = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const test = require('node:test');
const { spawnSync, loadEnvFile, accountName, redact } = require('./security');

function fixture(t) {
  const folder = fs.mkdtempSync(path.join(os.tmpdir(), 'xfn-test-'));
  const file = path.join(folder, 'config');
  t.after(() => fs.rmSync(folder, { recursive: true, force: true }));
  fs.writeFileSync(file, '', { mode: 0o600 });
  return file;
}

function fake(t) {
  const runs = [];
  t.mock.method(child, 'spawnSync', (cmd, args, opts) => {
    runs.push({ cmd, args, ...opts });
    return { status: 1, stderr: 'Failed at ' + process.env.BASE_RPC_URL, stdout: process.env.ETHERSCAN_API_KEY };
  });
  return runs;
}

test('only simple account names can reach Foundry', () => {
  assert.equal(accountName('ops-1'), 'ops-1');
  for (const n of [undefined, '', '../wallet', '--password', '0x' + 'a'.repeat(64)]) {
    assert.throws(() => accountName(n));
  }
});

test('reject legacy deployer and validator secrets, even if an account is also configured', t => {
  const file = fixture(t);
  for (const name of ['PRIVATE_KEY', 'VALIDATOR_B_PRIVATE_KEY', 'MNEMONIC', 'KEYSTORE_PASSWORD', 'NODE_OPTIONS']) {
    fs.writeFileSync(file, 'XFN_SALT=should-not-load\n' + name + '=canary');
    assert.throws(() => loadEnvFile(file));
    assert.notEqual(process.env.XFN_SALT, 'should-not-load');
  }
  fs.chmodSync(file, 0o644);
  fs.writeFileSync(file, 'XFN_ADMIN=public');
  assert.throws(() => loadEnvFile(file), /600/);
});

test('only the selected RPC and verification request get credentials', t => {
  const calls = fake(t);
  const rpc = process.env.BASE_RPC_URL = 'https://example.invalid/path/only-this-provider';
  const api = process.env.ETHERSCAN_API_KEY = 'only-this-explorer';
  process.env.UNRELATED_SECRET = 'do-not-inherit';
  const result = spawnSync('forge', ['script', 'sample', '--account', 'ops', '--rpc-url', rpc, '--verify'],
    { env: { XFN_ADMIN: 'admin', UNRELATED_SECRET: 'do-not-inherit' } });
  spawnSync('cast', ['nonce', 'owner', '--rpc-url', rpc]);
  spawnSync('forge', ['script', 'sample', '--verify', '--verifier-url', rpc]);
  spawnSync('git', ['status']);
  assert.equal(calls[0].env.XFN_ADMIN, 'admin');
  assert.equal(calls[0].env.XFN_DEPLOY_RPC_URL, rpc);
  assert.equal(calls[0].env.ETHERSCAN_API_KEY, api);
  assert.equal(calls[1].env.ETH_RPC_URL, rpc);
  assert.equal(calls[2].env.VERIFIER_URL, rpc);
  for (const call of calls) {
    assert.equal(call.env.UNRELATED_SECRET, undefined);
    assert.ok(!call.args.includes(rpc) && !call.args.includes(api));
    if (call !== calls[0]) assert.equal(call.env.ETHERSCAN_API_KEY, undefined);
  }
  assert.ok(!result.stderr.includes(rpc) && !result.stdout.includes(api));
  assert.ok(!redact(encodeURIComponent(rpc)).includes('only-this-provider'));
  assert.throws(() => spawnSync('cast', ['wallet', '--private-key', 'canary']));
});

test('all deployment entry points fail before network access with raw credentials', t => {
  const file = fixture(t);
  fs.writeFileSync(file, 'PRIVATE_KEY=never-print-this');
  for (const script of ['deploy.js', 'deploy-all.js', 'deploy-bridge.js', 'hyperliquid-big-blocks.js']) {
    const r = child.spawnSync(process.execPath, [path.join(__dirname, script), '--env-file', file], {
      encoding: 'utf8', env: { PATH: process.env.PATH }, timeout: 5000,
    });
    assert.equal(r.status, 1, script);
    assert.match(r.stderr, /plaintext signing credentials/);
    assert.doesNotMatch(r.stdout + r.stderr, /never-print-this/);
  }
});

test('chain listing masks configured endpoints and keeps exported values private', t => {
  const file = fixture(t);
  fs.writeFileSync(file, 'BASE_RPC_URL="https://example.invalid/never-show-this"\nXFN_KEYSTORE_ACCOUNT=ops\n');
  const r = child.spawnSync(process.execPath, [path.join(__dirname, 'deploy.js'), '--list', '--env-file', file], {
    encoding: 'utf8', env: { PATH: process.env.PATH, ETHERSCAN_API_KEY: 'other-canary' },
  });
  assert.equal(r.status, 0);
  assert.match(r.stdout, /BASE_RPC_URL/);
  assert.doesNotMatch(r.stdout + r.stderr, /never-show-this|other-canary/);
});

test('legacy keys in the shell prevent the deployment wrapper launching a child', t => {
  const calls = fake(t);
  const before = process.env.VALIDATOR_A_PRIVATE_KEY;
  t.after(() => {
    if (before === undefined) delete process.env.VALIDATOR_A_PRIVATE_KEY;
    else process.env.VALIDATOR_A_PRIVATE_KEY = before;
  });
  process.env.VALIDATOR_A_PRIVATE_KEY = 'canary';
  assert.throws(() => spawnSync(process.execPath, [path.join(__dirname, 'deploy.js')]), /plaintext/);
  assert.equal(calls.length, 0);
});
