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
// What is found is shown and also saved next to this script, as vanity-<the ID>.txt.
//
// The trying is done by vanity.c, which this compiles when it is first needed. That takes a C compiler: `cc`, or the
// one named in CC. What it finds is checked here against the library that builds the script.
//
// What is found holds for the compiled script as it is. Any change to the controller's code gives all IDs anew.
// Deploy with the same seed and the nonce found: deploy.mjs token <network> ... --seed <seed> --nonce <nonce>
import { execFileSync, spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { parseArgs } from 'node:util';

// Stands where the nonce will, while vanity.c looks for the place. Nothing else in the script looks like it.
export const PLACEHOLDER = 'a55a0ff0c33c9669';
/** The nonce for a number, as the 8 bytes that are put in the script. */
export const nonceOf = (number) => BigInt(number).toString(16).padStart(16, '0');
// A form that no ID has, for measuring: every digit an f.
const NOTHING = 'f'.repeat(56);

/** The compiled vanity.c. It is compiled once for each version of its source. Fails where there is no C compiler. */
export function engine() {
  const source = path.join(import.meta.dirname, 'vanity.c');
  const built = path.join(os.tmpdir(), `xfn-vanity-${createHash('sha256').update(fs.readFileSync(source)).digest('hex').slice(0, 16)}`);
  if (!fs.existsSync(built)) {
    try {
      execFileSync(process.env.CC || 'cc', ['-O3', '-pthread', '-o', `${built}.tmp`, source], { stdio: ['ignore', 'ignore', 'pipe'] });
    } catch (error) {
      throw new Error(`vanity.c could not be compiled. It needs a C compiler, cc or the one named in CC: ${error.stderr?.toString().trim() || error.message}`);
    }
    fs.renameSync(`${built}.tmp`, built);
  }
  return built;
}

/** Runs vanity.c on a script and returns the words of its answer, or null if it found nothing before it was stopped. */
function run(applied, mode, { prefix = '', suffix = '', threads = 1, from = 0 }, onProgress = () => {}) {
  return new Promise((resolve, reject) => {
    const child = spawn(engine(), [mode, prefix || '-', suffix || '-', String(threads), String(from)], { stdio: ['pipe', 'pipe', 'pipe'] });
    let [answer, said, complaint] = ['', '', ''];
    child.stdout.on('data', (data) => { answer += data; });
    child.stderr.on('data', (data) => {
      said += data;
      const lines = said.split('\n');
      said = lines.pop();
      for (const line of lines) {
        const progress = line.match(/^tried (\d+) rate (\d+) reached (\d+)$/);
        if (progress) onProgress({ tried: Number(progress[1]), rate: Number(progress[2]), reached: progress[3] });
        else complaint += `${line}\n`;
      }
    });
    child.on('error', reject);
    child.on('close', (code) => (code === 0
      ? resolve(answer.trim() ? answer.trim().split(' ') : null) : reject(new Error((complaint + said).trim() || `vanity.c stopped with ${code}`))));
    // It may have refused its arguments and gone before it read the script.
    child.stdin.on('error', () => {});
    child.stdin.end(applied);
  });
}

/** The ID that vanity.c computes for the nonce of a number, to compare with the library's. */
export const idOf = async (applied, number) => (await run(applied, 'id', { from: number }))[1];
/** How many nonces a second this machine tries. */
export const rateOf = async (applied, threads, seconds = 3) => Number((await run(applied, 'bench', { prefix: NOTHING, threads, from: seconds }))[1]);
/** The first number from `from` whose nonce gives an ID of the wanted form: `{ number, nonce, policy }`. */
export async function find(applied, wanted, onProgress) {
  const [, number, nonce, policy] = await run(applied, 'search', wanted, onProgress);
  return { number, nonce, policy };
}

const duration = (seconds) => {
  if (seconds < 90) return `${Math.max(1, Math.round(seconds))} seconds`;
  if (seconds < 5400) return `${Math.round(seconds / 60)} minutes`;
  if (seconds < 172_800) return `${(seconds / 3600).toFixed(1)} hours`;
  if (seconds < 63_072_000) return `${(seconds / 86_400).toFixed(1)} days`;
  return `${Math.round(seconds / 31_536_000).toLocaleString('en-US')} years`;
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
  const { prefix, suffix, from } = values;
  const threads = Number(values.threads);
  if (!/^[0-9a-f]{64}#\d+$/.test(values.seed)) throw new Error('--seed is an output of the deployer: <transaction>#<index>');
  if (!/^[0-9a-fA-F]*$/.test(prefix + suffix) || prefix.length + suffix.length === 0 || prefix.length + suffix.length > 56) {
    throw new Error('--prefix and --suffix are hexadecimal digits, at least one and at most 56 together');
  }
  if (!Number.isSafeInteger(threads) || threads < 1 || threads > 256 || !/^\d{1,19}$/.test(from)) throw new Error('--threads is from 1 to 256, --from a whole number');
  const xfn = await import('../src/xfn.mjs');
  const [txHash, outputIndex] = values.seed.split('#');
  const seed = { txHash, outputIndex: Number(outputIndex) };
  const policyOf = (nonce) => xfn.controllerScript({ config: () => ({ network: 'Mainnet' }) }, seed, nonce).hash;
  const applied = xfn.controllerApplied(seed, PLACEHOLDER);
  // The short way of hashing and the library's own have to agree, or what is found would be worth nothing.
  for (const number of [0, 1, 2 ** 40 + 7]) {
    if (await idOf(applied, number) !== policyOf(nonceOf(number))) throw new Error('vanity.c computes another ID than the library does');
  }
  const digits = prefix.length + suffix.length;
  console.log(`The policy from ${values.seed}\nwanted: ${prefix}...${suffix}, which one nonce in ${(16 ** digits).toLocaleString('en-US')} gives`);

  if (values.estimate) {
    const rate = await rateOf(applied, threads);
    console.log(`\nThis machine tries ${Math.round(rate).toLocaleString('en-US')} nonces a second with ${threads} threads.`);
    const row = (label, count) => console.log(`  ${label.padEnd(34)} ${duration(16 ** count / rate).padStart(14)} on average`);
    row(`${prefix}...${suffix} (${digits} digits)`, digits);
    if (prefix && suffix) {
      row(`${prefix}... only`, prefix.length);
      row(`...${suffix} only`, suffix.length);
      for (let n = Math.min(prefix.length, suffix.length) - 1; n >= 2; n--) row(`${prefix.slice(0, n)}...${suffix.slice(-n)}`, 2 * n);
    }
    return console.log('Half of all searches are over in 0.7 of the average, one in twenty takes 3 times as long.');
  }

  const started = Date.now();
  const found = await find(applied, { prefix, suffix, threads, from }, ({ tried, rate, reached }) => {
    console.log(`  ${tried.toLocaleString('en-US')} tried, ${rate.toLocaleString('en-US')} a second, about ${duration(Math.max(0, 16 ** digits - tried) / rate)} to go on average; `
      + `go on with --from ${reached}`);
  });
  if (policyOf(found.nonce) !== found.policy) throw new Error('What was found does not hold');
  const result = `policy  ${found.policy}
seed    ${values.seed}
nonce   ${found.nonce}

Keep the seed unspent, and deploy with:
  node deploy/deploy.mjs token <network> --admin <address> --key-file <file> --seed ${values.seed} --nonce ${found.nonce}`;
  // Kept next to this script too: a search can take days, and its answer should not hang on a terminal's window.
  const file = path.join(import.meta.dirname, `vanity-${found.policy}.txt`);
  fs.writeFileSync(file, `XFN's policy on Cardano with an ID of the form ${prefix}...${suffix}
Found ${new Date().toISOString()} after ${duration((Date.now() - started) / 1000)}, as number ${found.number}.
It holds for the controller's code as it was then, of which this is the hash without seed and nonce:
  ${createHash('sha256').update(xfn.controllerApplied(seed, '')).digest('hex')}  (the same seed, no nonce)

${result}
`);
  return console.log(`\nFound after ${duration((Date.now() - started) / 1000)}.\n${result.replace(/^(policy|seed|nonce)/gm, '  $1')}\n\nSaved in ${path.relative(process.cwd(), file)}`);
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) {
  main().catch((error) => {
    console.error(error.message);
    process.exitCode = 1;
  });
}
