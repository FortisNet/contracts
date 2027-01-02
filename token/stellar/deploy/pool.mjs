// What deployer_create_pool.mjs and deployer_topup_pool.mjs share: XFN in the Stellar network's own liquidity pool
// with XLM. See "Liquidity pools" in ../README.md.
//
// The network has one such pool for a pair of assets, with a fee of 0.3% for those who add to it, and nobody owns
// it: it exists as soon as an account opens a trustline to its shares. Whoever adds XFN and XLM gets shares, and
// whoever holds shares can take their part of both out again. The controller has no part in any of it.
//
// The Stellar CLI signs, as for the deployment. It has a command for adding to a pool and none for the trustline to
// a pool's shares, so that one transaction is an ordinary trustline with its line replaced before it is signed.
import child from 'node:child_process';
import crypto from 'node:crypto';
import { DeployError, horizon } from './deploy.mjs';
import { isAccount } from './metadata.mjs';

export const STROOPS = 10_000_000n;
const refuse = (message) => { throw new DeployError(message); };

/** An amount such as `1000` or `0.5` in base units, which Stellar counts in seven decimals. */
export function stroops(text, name) {
  if (!/^\d{1,12}(\.\d{1,7})?$/.test(text ?? '')) refuse(`--${name} is an amount such as 1000 or 0.5, with at most seven decimals`);
  const [whole, fraction = ''] = text.split('.');
  const amount = BigInt(whole) * STROOPS + BigInt(fraction.padEnd(7, '0'));
  if (amount <= 0n) refuse(`--${name} must be more than zero`);
  return amount;
}

/** Base units as an amount with seven decimals. */
export function amount(units) {
  const text = BigInt(units).toString().padStart(8, '0');
  return `${text.slice(0, -7).replace(/\B(?=(\d{3})+$)/g, ',')}.${text.slice(-7)}`;
}

const units = (text) => BigInt(String(text).replace('.', ''));

/**
 * A pool's address: base 32 of a version byte, its 32-byte ID and a checksum, as the CLI wants it. Horizon gives
 * the ID in hexadecimal.
 */
export function poolAddress(id) {
  const bytes = [11 << 3, ...Buffer.from(id, 'hex')];
  let crc = 0;
  for (const byte of bytes) {
    crc ^= byte << 8;
    for (let i = 0; i < 8; i++) crc = crc & 0x8000 ? ((crc << 1) ^ 0x1021) & 0xffff : (crc << 1) & 0xffff;
  }
  const bits = [...bytes, crc & 0xff, crc >> 8].map((b) => b.toString(2).padStart(8, '0')).join('');
  return bits.match(/.{1,5}/g).map((b) => 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567'[parseInt(b.padEnd(5, '0'), 2)]).join('');
}

/**
 * The ID of the network's pool of XLM and XFN of `issuer`, in hexadecimal: SHA-256 of the pool's parameters in
 * XDR, which are the two assets in the network's order and the fee. It is known before the pool exists.
 */
export function poolIdOf(issuer) {
  if (!isAccount(issuer)) refuse('The issuer must be a Stellar account (G...)');
  const bits = [...issuer].map((c) => 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567'.indexOf(c).toString(2).padStart(5, '0')).join('');
  const key = Buffer.from(bits.match(/.{8}/g).map((b) => parseInt(b, 2))).subarray(1, 33);
  const word = (value) => { const b = Buffer.alloc(4); b.writeUInt32BE(value); return b; };
  // LIQUIDITY_POOL_CONSTANT_PRODUCT; XLM; XFN as a four-letter asset of an Ed25519 account; 30 basis points.
  const parameters = Buffer.concat([word(0), word(0), word(1), Buffer.from('XFN\0'), word(0), key, word(30)]);
  return crypto.createHash('sha256').update(parameters).digest('hex');
}

/**
 * A price as the two whole numbers Stellar takes, each below 2^31: `numerator` base units of XLM for `denominator`
 * of XFN, scaled down until both fit. Rounded down, or up with `up`.
 */
export function price(numerator, denominator, up = false) {
  let [n, d] = [BigInt(numerator), BigInt(denominator)];
  const LIMIT = 2n ** 31n - 1n;
  while (n > LIMIT || d > LIMIT) {
    n = up ? (n + 1n) / 2n : n / 2n;
    d = up ? d / 2n : (d + 1n) / 2n;
  }
  if (n <= 0n || d <= 0n) refuse('The price of the pool is outside what the network can express');
  return `${n}:${d}`;
}

/** Runs the CLI with `input` on its standard input and returns what it prints. */
function cli(options, input, ...args) {
  const env = { ...process.env, STELLAR_NO_UPDATE_CHECK: '1' };
  for (const name of Object.keys(env)) if (/^(STELLAR|SOROBAN)_/.test(name) && !/CONFIG|NO_UPDATE/.test(name)) delete env[name];
  Object.assign(env, { STELLAR_RPC_URL: process.env.STELLAR_RPC_URL || options.network.rpc, STELLAR_NETWORK_PASSPHRASE: options.network.passphrase });
  const result = child.spawnSync('stellar', args, { env, input: input ?? undefined, encoding: 'utf8', stdio: [input === null ? 'ignore' : 'pipe', 'pipe', 'pipe'] });
  if (result.error) refuse(`Could not run the Stellar CLI: ${result.error.message}`);
  if (result.status !== 0) refuse(`stellar ${args.slice(0, 3).join(' ')} failed\n${result.stderr.trim()}`);
  return { output: result.stdout.trim(), hash: [...result.stderr.matchAll(/Signing transaction: ([0-9a-f]{64})/g)].at(-1)?.[1] ?? null };
}

/** The address of an identity of the CLI. */
export const addressOf = (options, identity) => cli(options, null, 'keys', 'public-key', identity).output;

/** Horizon follows the ledger with a short delay. */
async function eventually(read, what) {
  for (let i = 0; i < 30; i++) {
    const value = await read();
    if (value) return value;
    await new Promise((resolve) => { setTimeout(resolve, 1500); });
  }
  return refuse(`${what} did not appear in time`);
}

/** The pool of XLM and XFN of `issuer`, as Horizon has it, or null while nobody has opened it. */
export async function poolOf(options, issuer) {
  const found = (await horizon(options, `/liquidity_pools?reserves=native,XFN:${issuer}`))?._embedded?.records?.[0];
  if (!found) return null;
  const reserve = (native) => units(found.reserves.find((r) => (r.asset === 'native') === native).amount);
  return { id: found.id, address: poolAddress(found.id), xlm: reserve(true), xfn: reserve(false), shares: units(found.total_shares), holders: Number(found.total_trustlines) };
}

/** What `account` holds: XLM, XFN of `issuer`, shares of the pool, and how many entries it keeps a reserve for. */
export async function holdings(options, account, issuer, poolId) {
  const state = await horizon(options, `/accounts/${account}`);
  if (!state) refuse(`The account ${account} does not exist on this network`);
  const of = (test) => state.balances.find(test);
  const share = poolId ? of((b) => b.asset_type === 'liquidity_pool_shares' && b.liquidity_pool_id === poolId) : null;
  return {
    xlm: units(of((b) => b.asset_type === 'native').balance),
    xfn: units(of((b) => b.asset_code === 'XFN' && b.asset_issuer === issuer)?.balance ?? '0'),
    shares: share ? units(share.balance) : null, entries: state.subentry_count,
  };
}

/** Refuses unless the account can pay `xlm` and `xfn` and keep the reserve the network asks for its entries. */
export function mustAfford(held, xlm, xfn, newEntries) {
  // Half an XLM for the account's two base entries and for each further one, and one XLM to spare for fees.
  const reserve = (2n + BigInt(held.entries + newEntries)) * STROOPS / 2n + STROOPS;
  if (held.xfn < xfn) refuse(`The account holds ${amount(held.xfn)} XFN, less than the ${amount(xfn)} to add`);
  if (held.xlm < xlm + reserve) refuse(`The account holds ${amount(held.xlm)} XLM. It needs ${amount(xlm)} to add and ${amount(reserve)} for its reserve and fees`);
}

/** Opens the trustline of `identity` to the shares of the pool of XLM and XFN. Returns the transaction. */
export function trustPool(options, identity, issuer) {
  const built = cli(options, null, 'tx', 'new', 'change-trust', '--source-account', identity, '--line', `XFN:${issuer}`, '--build-only').output;
  const transaction = JSON.parse(cli(options, built, 'tx', 'decode').output);
  const operation = transaction.tx.tx.operations[0].body.change_trust;
  operation.line = { pool_share: { liquidity_pool_constant_product: { asset_a: 'native', asset_b: operation.line, fee: 30 } } };
  const signed = cli(options, cli(options, JSON.stringify(transaction), 'tx', 'encode').output, 'tx', 'sign', '--sign-with-key', identity);
  cli(options, signed.output, 'tx', 'send');
  return signed.hash;
}

/**
 * Adds up to `xlm` and `xfn` to the pool, at a price between `lowest` and `highest`. The network takes both in
 * the pool's own proportion and leaves the rest in the account. Returns the transaction and what the pool and the
 * account hold afterwards.
 */
export async function deposit(options, identity, issuer, pool, xlm, xfn, lowest, highest) {
  const account = addressOf(options, identity);
  const before = await holdings(options, account, issuer, pool.id);
  const { hash } = cli(options, null, 'tx', 'new', 'liquidity-pool-deposit', '--source-account', identity, '--liquidity-pool-id', pool.address,
    '--max-amount-a', String(xlm), '--max-amount-b', String(xfn), '--min-price', lowest, '--max-price', highest);
  const after = await eventually(async () => {
    const held = await holdings(options, account, issuer, pool.id);
    return held.shares !== null && held.shares > (before.shares ?? 0n) && held;
  }, 'The deposit');
  const now = await poolOf(options, issuer);
  // What went into the pool, read from the pool: the account's own XLM also paid the fee.
  return { transaction: hash, xlm: now.xlm - pool.xlm, xfn: now.xfn - pool.xfn, shares: after.shares - (before.shares ?? 0n), held: after, pool: now };
}

export { eventually };
