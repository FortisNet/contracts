import assert from 'node:assert/strict';
import test from 'node:test';
import { Wallet } from 'ethers';
import { bridgeNumber, readOptions } from '../deploy/deploy.mjs';
import * as x from '../src/xfn.mjs';

const admin = x.BRIDGE; // Any address will do.
const members = (count) => Array.from({ length: count }, () => Wallet.createRandom().address);

test('the deployment script refuses what cannot be right', () => {
  const token = ['token', 'devnet', '--payer', 'id.json', '--admin', admin];
  assert.equal(readOptions(token).genesisUnits, 10_000_000_000_000n);
  assert.equal(readOptions(token).broadcast, false);
  for (const [argv, reason] of [
    [['token', 'testnet', '--payer', 'id.json', '--admin', admin], /Usage/], [['token', 'devnet', '--admin', admin], /--payer/],
    [['token', 'devnet', '--payer', 'id.json'], /--admin/], [['token', 'devnet', '--payer', 'id.json', '--admin', x.NONE], /--admin/],
    [[...token, '--genesis', '2000000001'], /--genesis/], [[...token, '--metadata-uri', 'http://example.org/xfn.json'], /--metadata-uri/],
  ]) assert.throws(() => readOptions(argv), reason);

  const bridge = (a, qa, b, qb, chain = '1', ...more) => readOptions(['bridge', 'devnet', '--payer', 'id.json', '--remote-chain', chain,
    '--validators-a', a.join(','), '--quorum-a', String(qa), '--validators-b', b.join(','), '--quorum-b', String(qb), ...more]);
  const [a, b] = [members(16), members(16)];
  assert.equal(bridge(a, 16, b, 16).validators.quorumA, 16);
  assert.throws(() => bridge(a, 17, b, 1), /--quorum-a/);
  assert.throws(() => bridge(members(17), 1, b, 1), /1 to 16/);
  assert.throws(() => bridge(a, 1, [a[0].toLowerCase()], 1), /overlap/);
  assert.throws(() => bridge(a, 1, b, 1, '1103806595573'), /--remote-chain/, 'the bridge\'s own chain');
  assert.throws(() => bridge(a, 1, b, 1, '1', '--admin', admin), /leave out --admin/);
});

test('the bridge that replaces another gets an address of its own', () => {
  assert.equal(bridgeNumber({}), 1n);
  assert.equal(bridgeNumber({ bridge: { address: admin } }), 1n, 'a bridge recorded before bridges had numbers');
  assert.equal(bridgeNumber({ previousBridge: { address: admin } }), 2n);
  assert.equal(bridgeNumber({ previousBridge: { id: '2' } }), 3n);
  assert.equal(bridgeNumber({ bridge: { id: '2' }, previousBridge: { id: '1' } }), 2n, 'a run that was interrupted');
});
