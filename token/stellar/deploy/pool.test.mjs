// Tests of what the two pool scripts compute before they send anything. The deposits themselves are tested on a
// real network by ../integration/live.mjs.
//   node --test deploy/*.test.mjs
import assert from 'node:assert/strict';
import test from 'node:test';
import { DeployError } from './deploy.mjs';
import { amount, mustAfford, poolAddress, poolIdOf, price, stroops } from './pool.mjs';

const ISSUER = 'GA2KTJXIQ5TK4COEDHDTGZQT3YMA5KXETQSHS5EL72QN3O56FOWI74N2';

test('amounts are read and shown in Stellar\'s seven decimals, exactly', () => {
  assert.equal(stroops('1000', 'xfn'), 10_000_000_000n);
  assert.equal(stroops('0.5', 'xfn'), 5_000_000n);
  assert.equal(stroops('0.0000001', 'xfn'), 1n);
  assert.equal(stroops('123456789012.1234567', 'xfn'), 1_234_567_890_121_234_567n);
  for (const bad of [undefined, '', '0', '0.0', '-1', '1e3', '1,000', '1.12345678', 'abc', '1.', '.5', ' 1']) {
    assert.throws(() => stroops(bad, 'xfn'), DeployError, String(bad));
  }
  assert.equal(amount(10_000_000_000n), '1,000.0000000');
  assert.equal(amount(1n), '0.0000001');
  assert.equal(amount(99_990_000_000_000n), '9,999,000.0000000');
});

test('the pool of XFN and XLM is the one the public network has', () => {
  // As Horizon names the pool that deployer_create_pool.mjs opened on the public network.
  assert.equal(poolIdOf(ISSUER), '8b42e925018c60835da2d40882d7016d60d3ec042bc820cd0908a0ac17cd29cb');
  assert.equal(poolAddress(poolIdOf(ISSUER)), 'LCFUF2JFAGGGBA25ULKARAWXAFWWBU7MAQV4QIGNBEEKBLAXZUU4XLWD');
  // Another issuer has another pool, and a mistyped one has none.
  assert.notEqual(poolIdOf('GCX375DTODEVQVJZT4WRGG622B5VZYSO33ZFLU2I35K7E4MBIYZEPYYB'), poolIdOf(ISSUER));
  assert.throws(() => poolIdOf(`${ISSUER.slice(0, 55)}A`), DeployError);
});

test('a price fits the two numbers below 2^31 that the network takes', () => {
  const value = (text) => { const [n, d] = text.split(':').map(Number); return n / d; };
  const LIMIT = 2 ** 31 - 1;
  // Equal amounts are a price of exactly one, scaled down to fit.
  assert.equal(price(10_000_000_000n, 10_000_000_000n), '1250000000:1250000000');
  for (const [xlm, xfn] of [[10_000_000_000n, 10_000_000_000n], [999_931_291n, 1_000_128_420n], [1n, 3n], [20_004_580_000_000n, 100_000_000_000n], [1n, 2_000_000_000n]]) {
    const [low, high] = [price(xlm, xfn), price(xlm, xfn, true)];
    for (const text of [low, high]) assert.ok(text.split(':').every((part) => Number(part) > 0 && Number(part) <= LIMIT), text);
    const exact = Number(xlm) / Number(xfn);
    // Rounded down and up: the pool's own price lies between the two, and close to both.
    assert.ok(value(low) <= exact && exact <= value(high), `${low} ${exact} ${high}`);
    assert.ok(value(high) / value(low) < 1.000001 || xlm < 1000n, `${low} ${high}`);
  }
  assert.throws(() => price(0n, 5n), DeployError);
  // A price too small for those two numbers is refused, not rounded to nothing.
  assert.throws(() => price(7n, 10n ** 18n), DeployError);
});

test('a deposit is refused unless the account can pay it and keep its reserve', () => {
  const held = { xlm: 1_049_3168320n, xfn: 100_000_000_000_000n, entries: 1 };
  mustAfford(held, 10_000_000_000n, 10_000_000_000n, 2);
  assert.throws(() => mustAfford(held, 10_500_000_000n, 10_000_000_000n, 2), /needs .* for its reserve and fees/);
  assert.throws(() => mustAfford(held, 10_000_000_000n, 100_000_000_000_001n, 2), /less than/);
  // Two entries for the account, three it keeps, and one XLM to spare: 3.5 XLM.
  mustAfford({ xlm: 35_000_000n, xfn: 1n, entries: 1 }, 0n, 1n, 2);
  assert.throws(() => mustAfford({ xlm: 34_999_999n, xfn: 1n, entries: 1 }, 0n, 1n, 2), DeployError);
});
