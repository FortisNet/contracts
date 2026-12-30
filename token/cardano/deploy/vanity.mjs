#!/usr/bin/env node
// Looks for a nonce that gives XFN's policy on Cardano an ID of a wanted form, such as one that begins and ends like
// the token's address on EVM chains.
//
//   node deploy/vanity.mjs --seed <transaction>#<index> --prefix d608f --suffix bc464 [--threads 8] [--from 0]
//   node deploy/vanity.mjs --seed <transaction>#<index> --prefix d608f --suffix bc464 --estimate
//
// The ID of the policy is the hash of the controller with two values put in: the seed, an output of the deployer that
// the creation spends, and a nonce that the script ignores. So the seed is chosen first and has to stay unspent, and
// then nonces are tried, one hash each, until the ID fits. Every hexadecimal digit that is wanted makes that 16 times
// as much work: `--estimate` measures this machine and says how long it will take. Nothing is sent and no key is
// needed. The search can be stopped and gone on with from the number it reports (`--from`).
//
// What it finds holds for the compiled script as it is. Any change to the controller's code gives all IDs anew.
// Deploy with the same seed and the nonce found: deploy.mjs token <network> ... --seed <seed> --nonce <nonce>
import fs from 'node:fs';
import os from 'node:os';
import { parseArgs } from 'node:util';
import { Worker, isMainThread, parentPort, workerData } from 'node:worker_threads';
import { blake2b } from '@noble/hashes/blake2.js';

const NONCE_BYTES = 8;
const BLOCK = 128;
// Stands where the nonce will, while the place is looked for. Nothing else in the script looks like it.
const PLACEHOLDER = 'a55a0ff0c33c9669';
const hexOf = (bytes) => Buffer.from(bytes).toString('hex');

/**
 * What is hashed for a policy's ID, cut where the nonce is: everything before it is hashed once, and each nonce costs
 * only the hashing of the rest. `applied` is the script with the seed and the placeholder put in.
 */
export function template(applied) {
  const script = Buffer.from(applied, 'hex');
  // The script is a CBOR byte string; the ledger hashes the language's tag, 3 for Plutus V3, and what the string holds.
  const header = { 0x58: 2, 0x59: 3, 0x5a: 5 }[script[0]];
  if (!header) throw new Error('Not a script');
  const hashed = Buffer.concat([Buffer.from([3]), script.subarray(header)]);
  const place = hashed.indexOf(Buffer.from(PLACEHOLDER, 'hex'));
  if (place < 0 || hashed.indexOf(Buffer.from(PLACEHOLDER, 'hex'), place + 1) >= 0) throw new Error('The place of the nonce is not clear');
  const cut = Math.floor(place / BLOCK) * BLOCK;
  return { before: new Uint8Array(hashed.subarray(0, cut)), rest: new Uint8Array(hashed.subarray(cut)), at: place - cut };
}

/** The nonce for a number, as the 8 bytes that are put in the script. */
export const nonceOf = (number) => {
  const nonce = Buffer.alloc(NONCE_BYTES);
  nonce.writeUInt32BE(Math.floor(number / 2 ** 32), 0);
  nonce.writeUInt32BE(number >>> 0, 4);
  return nonce.toString('hex');
};

/** Whether an ID, as bytes, begins with `prefix` and ends with `suffix`, both in hexadecimal digits. */
function fits(prefix, suffix) {
  const digits = (text) => [...text.toLowerCase()].map((digit) => parseInt(digit, 16));
  const [head, tail] = [digits(prefix), digits(suffix)];
  const digit = (id, i) => ((i & 1) ? id[i >> 1] & 15 : id[i >> 1] >> 4);
  return (id) => {
    for (let i = 0; i < head.length; i++) if (digit(id, i) !== head[i]) return false;
    for (let i = 0; i < tail.length; i++) if (digit(id, 56 - tail.length + i) !== tail[i]) return false;
    return true;
  };
}

/**
 * Tries the numbers `from`, `from + step`, ... as nonces, `tries` of them, and returns the first that fits with its
 * ID, or null.
 */
export function search({ before, rest, at }, { prefix = '', suffix = '', from = 0, step = 1, tries }) {
  const midway = blake2b.create({ dkLen: 28 }).update(before);
  const isWanted = fits(prefix, suffix);
  const bytes = new Uint8Array(rest);
  const view = new DataView(bytes.buffer);
  for (let i = 0, number = from; i < tries; i++, number += step) {
    view.setUint32(at, Math.floor(number / 2 ** 32));
    view.setUint32(at + 4, number >>> 0);
    const id = midway.clone().update(bytes).digest();
    if (isWanted(id)) return { number, nonce: nonceOf(number), policy: hexOf(id) };
  }
  return null;
}

if (!isMainThread) {
  const { shape, wanted, from, step, thread } = workerData;
  const BATCH = 50_000;
  for (let at = from; ; at += BATCH * step) {
    const found = search(shape, { ...wanted, from: at, step, tries: BATCH });
    parentPort.postMessage(found ? { found } : { tried: BATCH, reached: at + BATCH * step - thread, thread });
    if (found) break;
  }
}

const duration = (seconds) => {
  if (seconds < 90) return `${Math.max(1, Math.round(seconds))} seconds`;
  if (seconds < 5400) return `${Math.round(seconds / 60)} minutes`;
  if (seconds < 172_800) return `${(seconds / 3600).toFixed(1)} hours`;
  if (seconds < 63_072_000) return `${(seconds / 86_400).toFixed(1)} days`;
  return `${Math.round(seconds / 31_536_000)} years`;
};

async function main() {
  const { values } = parseArgs({ strict: true, options: {
    seed: { type: 'string' }, prefix: { type: 'string', default: '' }, suffix: { type: 'string', default: '' },
    threads: { type: 'string', default: String(Math.max(1, os.availableParallelism() - 1)) }, from: { type: 'string', default: '0' },
    estimate: { type: 'boolean', default: false }, help: { type: 'boolean', default: false },
  } });
  if (values.help || !values.seed) {
    const text = fs.readFileSync(import.meta.filename, 'utf8').split('\n').slice(1);
    return console.log(text.slice(0, text.findIndex((line) => !line.startsWith('//'))).map((line) => line.slice(3)).join('\n'));
  }
  const { prefix, suffix } = values;
  const [threads, from] = [Number(values.threads), Number(values.from)];
  if (!/^[0-9a-f]{64}#\d+$/.test(values.seed)) throw new Error('--seed is an output of the deployer: <transaction>#<index>');
  if (!/^[0-9a-fA-F]*$/.test(prefix + suffix) || prefix.length + suffix.length === 0 || prefix.length + suffix.length > 56) {
    throw new Error('--prefix and --suffix are hexadecimal digits, at least one and at most 56 together');
  }
  if (!Number.isSafeInteger(threads) || threads < 1 || !Number.isSafeInteger(from) || from < 0) throw new Error('--threads and --from are whole numbers');
  // The library that builds the script is only needed here, not in the threads that hash.
  const xfn = await import('../src/xfn.mjs');
  const [txHash, outputIndex] = values.seed.split('#');
  const seed = { txHash, outputIndex: Number(outputIndex) };
  const policyOf = (nonce) => xfn.controllerScript({ config: () => ({ network: 'Mainnet' }) }, seed, nonce).hash;
  const shape = template(xfn.controllerApplied(seed, PLACEHOLDER));
  // The short way and the library's own have to agree, or what is found would be worth nothing.
  for (const number of [0, 1, 2 ** 40 + 7]) {
    const { policy } = search(shape, { from: number, tries: 1 });
    if (policy !== policyOf(nonceOf(number))) throw new Error('This script computes another ID than the library does');
  }
  const wanted = { prefix, suffix };
  const expected = 16 ** (prefix.length + suffix.length);
  console.log(`The policy from ${values.seed}\nwanted: ${prefix || ''}...${suffix || ''}, which one nonce in ${expected.toLocaleString('en-US')} gives`);

  let tried = 0;
  // Each thread tries every `threads`-th number. All numbers below the least any of them has reached are done.
  const reached = Array.from({ length: threads }, () => from);
  const started = Date.now();
  const rate = () => tried / Math.max(0.001, (Date.now() - started) / 1000);
  const workers = Array.from({ length: threads }, (_, i) => new Worker(import.meta.filename, { workerData: { shape, wanted, from: from + i, step: threads, thread: i } }));
  const stop = () => Promise.all(workers.map((worker) => worker.terminate()));
  const found = await new Promise((resolve, reject) => {
    const report = setInterval(() => {
      const left = Math.max(0, expected - tried) / rate();
      console.log(`  ${tried.toLocaleString('en-US')} tried, ${Math.round(rate()).toLocaleString('en-US')} a second, about ${duration(left)} to go on average; `
        + `go on with --from ${Math.min(...reached)}`);
    }, 60_000);
    const done = (value) => { clearInterval(report); clearTimeout(estimate); resolve(value); };
    const estimate = values.estimate ? setTimeout(() => done(null), 3000) : undefined;
    for (const worker of workers) {
      worker.on('error', reject);
      worker.on('message', (message) => {
        if (message.found) return done(message.found);
        tried += message.tried;
        reached[message.thread] = message.reached;
        return undefined;
      });
    }
  });
  await stop();
  if (!found) {
    const perSecond = rate();
    console.log(`\nThis machine tries ${Math.round(perSecond).toLocaleString('en-US')} nonces a second with ${threads} threads.`);
    const row = (label, digits) => console.log(`  ${label.padEnd(34)} ${duration(16 ** digits / perSecond).padStart(12)} on average`);
    row(`${prefix}...${suffix} (${prefix.length + suffix.length} digits)`, prefix.length + suffix.length);
    if (prefix && suffix) {
      row(`${prefix}... only`, prefix.length);
      row(`...${suffix} only`, suffix.length);
      for (let n = Math.min(prefix.length, suffix.length) - 1; n >= 2; n--) row(`${prefix.slice(0, n)}...${suffix.slice(-n)}`, 2 * n);
    }
    return console.log('Half of all searches are over in 0.7 of the average, one in twenty takes 3 times as long.');
  }
  if (policyOf(found.nonce) !== found.policy) throw new Error('What was found does not hold');
  return console.log(`
Found after ${duration((Date.now() - started) / 1000)}.
  policy  ${found.policy}
  seed    ${values.seed}
  nonce   ${found.nonce}

Keep the seed unspent, and deploy with:
  node deploy/deploy.mjs token <network> --admin <address> --key-file <file> --seed ${values.seed} --nonce ${found.nonce}`);
}

if (isMainThread && process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) {
  main().catch((error) => {
    console.error(error.message);
    process.exitCode = 1;
  });
}
