#!/usr/bin/env node
// Issues XFN on Stellar and deploys its contracts, then checks the result. See "Deploy" in ../README.md.
//
//   node deploy/deploy.mjs token testnet --admin G... --issuer xfn-issuer --deployer deployer
//   node deploy/deploy.mjs bridge testnet --admin G... --deployer deployer --remote-chain 11155111 \
//     --validators-a 0x...,0x... --quorum-a 2 --validators-b 0x...,0x... --quorum-b 2
//
// Shows the plan and sends nothing unless given --broadcast. With it, each step looks at the network first and
// is skipped if it is done, so a run that was interrupted is finished by running it again.
//
// `token` ends by locking the issuer account for good, after proving that the controller already administers the
// asset. From then on nobody, including the issuer, can create XFN outside the controller's rules.
//
// The issuer's home domain is locked in with it. On the public network the script therefore first requires that
// https://token.fortisnet.io/.well-known/stellar.toml serves ../metadata/stellar.toml, which metadata.mjs writes.
//
// The contracts cannot be replaced once deployed. On the public network the script therefore deploys only a build
// that GitHub has attested it made from this repository (SEP-55): push a tag xfn-stellar-v<version> first, which
// runs the release workflow, and deploy from that commit.
//
// It needs Node.js 22+, Rust and the Stellar CLI 30+, and has no npm dependencies. `--issuer` and `--deployer`
// are names of identities in the Stellar CLI; the CLI signs, and the script never sees a secret key.
import child from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline/promises';
import { parseArgs } from 'node:util';
import { HOME_DOMAIN, checkLive, isAccount, isContract } from './metadata.mjs';

const PROJECT = path.resolve(import.meta.dirname, '..');
const REPOSITORY = path.resolve(PROJECT, '../..');
const ASSIGNED = 2n ** 32n + 148n; // 2^32 plus Stellar's SLIP-44 number; see ../../protocol/protocol.mjs
const TEST = 2n ** 40n;

export const NETWORKS = {
  mainnet: {
    chainId: ASSIGNED, passphrase: 'Public Global Stellar Network ; September 2015',
    rpc: 'https://mainnet.sorobanrpc.com', horizon: 'https://horizon.stellar.org',
  },
  testnet: {
    chainId: TEST + ASSIGNED, passphrase: 'Test SDF Network ; September 2015',
    rpc: 'https://soroban-testnet.stellar.org', horizon: 'https://horizon-testnet.stellar.org',
  },
  // For ../integration, against a network in Docker.
  local: {
    chainId: TEST + ASSIGNED, passphrase: 'Standalone Network ; February 2017',
    rpc: 'http://127.0.0.1:8000/rpc', horizon: 'http://127.0.0.1:8000',
  },
};
const UNIT = 1_000_000n;
const MAX_SUPPLY = 2_000_000_000n; // whole XFN
const DEFAULT_MAX_BRIDGE_MINT = 1_000_000n * UNIT;

export class DeployError extends Error {}
const refuse = (message) => { throw new DeployError(message); };
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);

// ---------------------------------------------------------------- input

export function readOptions(argv) {
  const { values, positionals } = parseArgs({
    args: argv, allowPositionals: true, strict: true,
    options: {
      admin: { type: 'string' }, issuer: { type: 'string' }, deployer: { type: 'string' },
      genesis: { type: 'string', default: '10000000' }, 'remote-chain': { type: 'string' },
      'validators-a': { type: 'string' }, 'validators-b': { type: 'string' },
      'quorum-a': { type: 'string' }, 'quorum-b': { type: 'string' },
      wasm: { type: 'string' }, records: { type: 'string', default: path.join(import.meta.dirname, 'deployments.json') },
      broadcast: { type: 'boolean', default: false }, 'allow-single-key-admin': { type: 'boolean', default: false },
      help: { type: 'boolean', default: false },
    },
  });
  if (values.help) return { help: true };
  const [kind, networkName, ...rest] = positionals;
  if (!['token', 'bridge'].includes(kind) || !Object.hasOwn(NETWORKS, networkName ?? '') || rest.length) {
    refuse('Usage: deploy.mjs <token|bridge> <testnet|mainnet> --admin <address> [options]');
  }
  if (!isAccount(values.admin) && !isContract(values.admin)) refuse('--admin must be an account (G...) or contract (C...), typed exactly');
  for (const name of kind === 'token' ? ['issuer', 'deployer'] : ['deployer']) {
    if (!/^[a-zA-Z0-9_][a-zA-Z0-9_-]{0,62}$/.test(values[name] ?? '') || /^S[A-Z2-7]{55}$/.test(values[name])) {
      refuse(`--${name} must be the name of a Stellar CLI identity`);
    }
  }
  if (values.issuer && values.issuer === values.deployer) refuse('The issuer gets locked, so the deployer must be another account');
  if (values.wasm && networkName !== 'local') refuse('--wasm is only for tests');
  const options = { ...values, kind, networkName, network: NETWORKS[networkName] };
  if (kind === 'token') {
    if (!/^\d+$/.test(values.genesis) || BigInt(values.genesis) > MAX_SUPPLY) refuse(`--genesis is in whole XFN, from 0 to ${MAX_SUPPLY}`);
    options.genesisUnits = BigInt(values.genesis) * UNIT;
    return options;
  }
  if (!/^[1-9]\d*$/.test(values['remote-chain'] ?? '') || BigInt(values['remote-chain']) >= 2n ** 64n
    || BigInt(values['remote-chain']) === options.network.chainId) refuse('--remote-chain must be the chain ID of the other side');
  const group = (name) => {
    const members = (values[`validators-${name}`] ?? '').split(',').filter(Boolean).map((v) => v.trim().toLowerCase());
    if (!members.length || members.length > 16 || members.some((v) => !/^0x[0-9a-f]{40}$/.test(v) || /^0x0+$/.test(v))) {
      refuse(`--validators-${name} needs 1 to 16 Ethereum addresses`);
    }
    const quorum = values[`quorum-${name}`];
    if (!/^[1-9]\d*$/.test(quorum ?? '') || Number(quorum) > members.length) refuse(`--quorum-${name} must be from 1 to ${members.length}`);
    return [members.map((v) => v.slice(2)), Number(quorum)];
  };
  const [[groupA, quorumA], [groupB, quorumB]] = [group('a'), group('b')];
  if (new Set([...groupA, ...groupB]).size !== groupA.length + groupB.length) refuse('A validator is listed twice; the two groups must not overlap');
  options.validators = { group_a: groupA, group_b: groupB, quorum_a: quorumA, quorum_b: quorumB };
  return options;
}

// ---------------------------------------------------------------- network

const rpcUrl = (network) => process.env.STELLAR_RPC_URL || network.rpc;
const redact = (text) => [process.env.STELLAR_RPC_URL, process.env.STELLAR_HORIZON_URL].filter(Boolean)
  .reduce((result, url) => result.replaceAll(url, '[endpoint]'), String(text));

export function run(command, args, { network } = {}) {
  const env = { ...process.env, STELLAR_NO_UPDATE_CHECK: '1' };
  // Nothing outside the command line may choose the network or the signer.
  for (const name of Object.keys(env)) if (/^(STELLAR|SOROBAN)_/.test(name) && !/CONFIG|NO_UPDATE/.test(name)) delete env[name];
  if (network) Object.assign(env, { STELLAR_RPC_URL: rpcUrl(network), STELLAR_NETWORK_PASSPHRASE: network.passphrase });
  const result = child.spawnSync(command, args, {
    cwd: PROJECT, env, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024, stdio: ['inherit', 'pipe', 'pipe'],
  });
  if (result.error) refuse(`Could not run ${command}: ${result.error.message}`);
  if (result.status !== 0) refuse(redact(`${command} ${args.slice(0, 3).join(' ')} failed\n${result.stderr}${result.stdout}`.trim()));
  // The CLI names each transaction it signs; the last one is the one that did what was asked.
  sentLast = [...result.stderr.matchAll(/Signing transaction: ([0-9a-f]{64})/g)].at(-1)?.[1] ?? null;
  return result.stdout.trim();
}
let sentLast = null;
/** The hash of the transaction the last command sent, if it sent one. */
const sent = () => sentLast;
export const stellar = (options, ...args) => run('stellar', args, { network: options.network });

/** Calls a contract function; `source` signs. Reading sends nothing. */
function call(options, contract, source, fn, ...args) {
  const output = stellar(options, 'contract', 'invoke', '--id', contract, '--source-account', source, '--send',
    source === options.deployer && args.at(-1) === READ ? 'no' : 'yes', '--', fn, ...args.filter((a) => a !== READ));
  return output ? JSON.parse(output) : null;
}
const READ = Symbol('read');
export const read = (options, contract, fn) => call(options, contract, options.deployer, fn, READ);

export async function horizon(options, route) {
  const base = process.env.STELLAR_HORIZON_URL || options.network.horizon;
  const response = await fetch(`${base}${route}`, { signal: AbortSignal.timeout(20_000) });
  if (response.status === 404) return null;
  if (!response.ok) refuse(`Horizon answered HTTP ${response.status}`);
  return response.json();
}

/** Horizon follows the ledger with a short delay. */
async function eventually(readValue, what) {
  for (let i = 0; i < 20; i++) {
    const value = await readValue();
    if (value) return value;
    await new Promise((resolve) => { setTimeout(resolve, 1500); });
  }
  return refuse(`${what} did not appear in time`);
}

export const isLocked = (account) => account.signers.every((s) => s.weight === 0);

/**
 * All XFN of `issuer` that exists, in Stellar base units (7 decimals): in trustlines of every kind, in claimable
 * balances, in liquidity pools and in contracts. Trustlines alone would miss XFN that was issued into the others.
 */
export async function issued(options, issuer) {
  const found = (await horizon(options, `/assets?asset_code=XFN&asset_issuer=${issuer}`))._embedded.records;
  const units = (amount) => {
    const [whole, fraction = ''] = String(amount ?? '0').split('.');
    return BigInt(whole) * 10_000_000n + BigInt(fraction.padEnd(7, '0').slice(0, 7) || '0');
  };
  return found.reduce((sum, a) => sum + [...Object.values(a.balances ?? {}), a.claimable_balances_amount,
    a.liquidity_pools_amount, a.contracts_amount, a.archived_contracts_amount].reduce((part, b) => part + units(b), 0n), 0n);
}

/**
 * The transaction that minted the genesis supply: the first mint of XFN to the genesis recipient. Horizon lists it
 * among the recipient's operations. Returns its hash, ledger and time, or null if it is not found, which is so for
 * a recipient that is a contract.
 */
export async function genesisMint(options, issuer, recipient) {
  if (!isAccount(recipient)) return null;
  let route = `/accounts/${recipient}/operations?order=asc&limit=200`;
  for (let page = 0; route && page < 10; page++) {
    const answer = await horizon(options, route);
    const records = answer?._embedded?.records ?? [];
    const mint = records.find((operation) => (operation.asset_balance_changes ?? []).some((change) => change.type === 'mint'
      && change.to === recipient && change.asset_code === 'XFN' && change.asset_issuer === issuer));
    if (mint) {
      const transaction = await horizon(options, `/transactions/${mint.transaction_hash}`);
      return { hash: mint.transaction_hash, ledger: transaction?.ledger ?? null, time: mint.created_at };
    }
    const next = records.length === 200 ? answer._links?.next?.href : null;
    route = next ? next.slice(next.indexOf('/accounts/')) : null;
  }
  return null;
}

/** On the public network, the info file has to be online before anything permanent names its address. */
const mustPublish = (options) => options.networkName === 'mainnet' || Boolean(process.env.XFN_STELLAR_TOML_URL);

const SOURCE_REPO = 'FortisNet/contracts';
const RELEASE_WORKFLOW = '.github/workflows/stellar-release.yml';
const RELEASE_TAG = /^refs\/tags\/xfn-stellar-v/;

/**
 * Every attestation GitHub holds that its release workflow built the Wasm with this SHA-256 from a release tag of
 * this repository, as SEP-55 has explorers look it up: the commit and the tag of each. Several commits can build
 * the same Wasm, since a change to a README changes no contract, so there can be several.
 *
 * GitHub keeps only attestations that workflows of the repository made. Their signatures are not checked here;
 * `signed` does that. A failure to ask is an error, never "no attestation". XFN_ATTESTATION_API is for the tests.
 */
export async function attestations(hash) {
  const base = process.env.XFN_ATTESTATION_API || 'https://api.github.com';
  const found = [];
  let url = `${base}/repos/${SOURCE_REPO}/attestations/sha256:${hash}?per_page=100`;
  for (let page = 0; url && page < 20; page++) {
    const response = await fetch(url, {
      headers: { accept: 'application/vnd.github+json', 'x-github-api-version': '2022-11-28' }, signal: AbortSignal.timeout(20_000),
    }).catch((error) => refuse(`GitHub could not be asked for the build's attestation: ${error.cause?.code ?? error.message}`));
    if (response.status === 404) break;
    if (!response.ok) refuse(`GitHub answered HTTP ${response.status} when asked for the build's attestation`);
    for (const { bundle } of (await response.json()).attestations ?? []) {
      let statement;
      try { statement = JSON.parse(Buffer.from(bundle.dsseEnvelope.payload, 'base64').toString()); } catch { continue; }
      const build = statement.predicate?.buildDefinition;
      const [source, workflow] = [build?.resolvedDependencies?.[0], build?.externalParameters?.workflow];
      const ref = String(workflow?.ref ?? '');
      if (statement.subject?.some((subject) => subject.digest?.sha256 === hash)
        && workflow?.repository === `https://github.com/${SOURCE_REPO}` && workflow.path === RELEASE_WORKFLOW && RELEASE_TAG.test(ref)
        && source?.uri === `git+https://github.com/${SOURCE_REPO}@${ref}` && /^[0-9a-f]{40}$/.test(source.digest?.gitCommit ?? '')) {
        found.push({ commit: source.digest.gitCommit, ref });
      }
    }
    url = /<([^>]+)>;\s*rel="next"/.exec(response.headers.get('link') ?? '')?.[1] ?? null;
  }
  return found;
}

/**
 * Has GitHub's own tool check the signature of the attestation that `file` was built by the release workflow from
 * `build.commit` at `build.ref`. Returns nothing when it holds and refuses otherwise, saying whether the check
 * failed or could not be made.
 */
export function signed(file, build) {
  const result = child.spawnSync('gh', ['attestation', 'verify', file, '--repo', SOURCE_REPO,
    '--signer-workflow', `${SOURCE_REPO}/${RELEASE_WORKFLOW}`, '--source-digest', build.commit, '--source-ref', build.ref], { encoding: 'utf8' });
  if (result.error) refuse(`The attestation's signature could not be checked: the GitHub CLI (gh) is needed for it (${result.error.code ?? result.error.message})`);
  if (result.status !== 0) refuse(`The attestation's signature was not accepted:\n${(result.stderr || result.stdout).trim().split('\n').at(-1)}`);
}

/**
 * On the public network, only a build that GitHub attested is deployed, from the commit it was built from, and only
 * once the attestation's signature is checked. Returns what to record of it.
 */
async function attested(options, code, source) {
  const standIn = Boolean(process.env.XFN_ATTESTATION_API);
  if (options.networkName !== 'mainnet' && !standIn) return {};
  const all = await attestations(code.hash);
  const found = all.find((build) => build.commit === source.commit);
  // A plan may be made before the tag is pushed; it says what is missing.
  if (!options.broadcast) return { attestedBuild: found, missing: !found };
  if (!found && all.length) {
    refuse(`GitHub attested this build from ${all.map((build) => `commit ${build.commit} (${build.ref})`).join(' and ')}, not from the commit `
      + 'checked out.\nCheck one of them out, or push a release tag of this commit.');
  }
  if (!found) {
    refuse(`GitHub has not attested this build (${code.hash}).\nPush a tag xfn-stellar-v<version> of this commit, which runs the `
      + 'release workflow, and try again.\nIf the workflow built another hash from the same commit, the build is not reproducible here: do not deploy.');
  }
  // A stand-in for GitHub cannot sign, so the tests stop at the lookup.
  if (!standIn) signed(code.file, found);
  return { attestedBuild: { ...found, signatureChecked: !standIn } };
}

// ---------------------------------------------------------------- records and source

const readRecords = (options) => (fs.existsSync(options.records) ? JSON.parse(fs.readFileSync(options.records, 'utf8')) : {});
export const recorded = (options) => readRecords(options)[options.networkName] ?? {};
export function record(options, key, entry) {
  const records = readRecords(options);
  (records[options.networkName] ??= { chainId: String(options.network.chainId) })[key] = entry;
  fs.writeFileSync(`${options.records}.tmp`, `${JSON.stringify(records, null, 2)}\n`);
  fs.renameSync(`${options.records}.tmp`, options.records);
}

function sourceState(options) {
  const changed = run('git', ['-C', REPOSITORY, 'status', '--porcelain', '--', 'token/stellar', ':!token/stellar/deploy/deployments.json']);
  if (changed && options.networkName === 'mainnet') refuse('Commit the contract sources first, so the deployed code can be traced to a commit');
  // With the commit, what it takes to build the same Wasm again years later.
  const tools = { rust: run('rustc', ['--version']), stellarCli: run('stellar', ['--version']).split('\n')[0] };
  return { commit: run('git', ['-C', REPOSITORY, 'rev-parse', 'HEAD']), dirtyTree: changed !== '', tools };
}

/** Builds the contracts and returns the path and hash of one of them. */
export function build(options, name) {
  // One script builds what is deployed, attested and verified; see ../build.sh.
  if (!options.wasm) run('sh', ['build.sh']);
  const file = path.join(options.wasm ?? path.join(PROJECT, 'target/wasm32v1-none/release'), `xfn_${name}.wasm`);
  return { file, hash: crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex') };
}

async function checkAdmin(options) {
  if (options.admin.startsWith('C')) return 'contract';
  const account = await horizon(options, `/accounts/${options.admin}`);
  if (!account) return refuse('The administrator account does not exist on this network');
  const threshold = account.thresholds.med_threshold;
  const single = account.signers.some((s) => s.weight > 0 && s.weight >= threshold);
  if (single && options.networkName === 'mainnet' && !options['allow-single-key-admin']) {
    refuse('One key alone controls the administrator. Use a multisig account or a contract, or pass --allow-single-key-admin');
  }
  return single ? 'account with a single key' : 'multisig account';
}

async function confirm(options, question, word) {
  if (options.networkName !== 'mainnet') return;
  if (!process.stdin.isTTY) refuse('A mainnet deployment has to be confirmed in a terminal');
  const terminal = readline.createInterface({ input: process.stdin, output: process.stdout });
  const answer = await terminal.question(`\n${question} Type ${word} to continue: `);
  terminal.close();
  if (answer.trim() !== word) refuse('Not confirmed; stopped here');
}

export function report(checks) {
  for (const [label, passed] of checks) console.log(`  ${passed ? 'ok  ' : 'FAIL'} ${label}`);
  if (checks.some(([, passed]) => !passed)) refuse('This is not what was intended. Do not use it.');
}
export const show = (rows) => { for (const [name, value] of rows) console.log(`  ${name.padEnd(15)} ${value}`); };

// ---------------------------------------------------------------- token

async function deployToken(options) {
  const source = sourceState(options);
  const issuer = run('stellar', ['keys', 'public-key', options.issuer]);
  const deployer = run('stellar', ['keys', 'public-key', options.deployer]);
  if (issuer === options.admin || deployer === issuer) refuse('The issuer must be an account of its own');
  const adminKind = await checkAdmin(options);
  const asset = `XFN:${issuer}`;
  const token = stellar(options, 'contract', 'id', 'asset', '--asset', asset);
  const code = build(options, 'controller');
  const proof = await attested(options, code, source);
  const account = await horizon(options, `/accounts/${issuer}`);
  if (!account) refuse('The issuer account does not exist yet. Fund it first');
  const entry = recorded(options).token ?? { issuer, token, admin: options.admin, genesisSupply: String(options.genesisUnits), ...source, ...proof };
  if (entry.issuer !== issuer || entry.admin !== options.admin || entry.genesisSupply !== String(options.genesisUnits)) {
    refuse('deployments.json already describes another XFN on this network. A second one would be a separate token');
  }

  console.log('Plan');
  show([
    ['network', `${options.networkName} (chain ${options.network.chainId})`], ['asset', asset], ['asset contract', token],
    ['administrator', `${options.admin} (${adminKind})`], ['deployer', deployer],
    ['genesis supply', `${BigInt(options.genesis).toLocaleString('en-US')} XFN, permanent`],
    ['controller code', `${code.hash}${proof.attestedBuild ? `, attested by GitHub from ${proof.attestedBuild.ref}` : proof.missing ? ', NOT attested by GitHub yet' : ''}`],
    ['commit', `${source.commit.slice(0, 12)}${source.dirtyTree ? ', with uncommitted changes' : ''}`],
    ['home domain', `${HOME_DOMAIN}, permanent`], ['last step', 'lock the issuer account for good'],
  ]);
  if (!options.broadcast) return console.log('\nNothing was sent. Add --broadcast to deploy.');
  // Before the first step and again before the last: the home domain cannot be changed once the issuer is locked.
  if (mustPublish(options)) console.log(`\n${await checkLive(issuer)} serves the asset's info file`);

  if (!entry.controller) {
    if (isLocked(account)) refuse('The issuer is already locked, and there is no record of a controller');
    if (await issued(options, issuer) > 0n) refuse('This issuer has already issued XFN');
    if (Object.entries(account.flags).some(([, on]) => on)) refuse('The issuer has authorization or clawback flags set. Use a fresh account');
    if (account.signers.length !== 1) refuse('The issuer has additional signers. Use a fresh account');
    await confirm(options, 'This deploys to the public network.', 'mainnet');
    entry.transactions = {};
    if (account.home_domain !== HOME_DOMAIN) {
      stellar(options, 'tx', 'new', 'set-options', '--source-account', options.issuer, '--home-domain', HOME_DOMAIN);
      entry.transactions.homeDomain = sent();
      console.log(`\nHome domain set to ${HOME_DOMAIN}`);
    }
    try {
      stellar(options, 'contract', 'asset', 'deploy', '--asset', asset, '--source-account', options.deployer);
    } catch (error) {
      // Anyone may deploy an asset's contract, always at the same address and with the issuer in charge.
      if (!/exist/i.test(error.message)) throw error;
    }
    entry.controller = stellar(options, 'contract', 'deploy', '--wasm', code.file, '--source-account', options.deployer, '--',
      '--admin', options.admin, '--token', token, '--genesis_supply', String(options.genesisUnits));
    entry.transactions.controller = sent();
    entry.wasmHash = code.hash;
    record(options, 'token', entry);
    console.log(`Controller deployed at ${entry.controller}`);
  }

  console.log('\nChecking the controller before giving it the asset');
  const config = read(options, entry.controller, 'config');
  const initial = config.pending_genesis === entry.genesisSupply && config.supply === '0';
  const code2 = stellar(options, 'contract', 'info', 'hash', '--contract-id', entry.controller);
  report([
    ['its code is exactly this build', code2 === code.hash],
    ['administrator, asset, issuer and genesis recipient are the intended ones', config.admin === options.admin
      && config.token === token && config.issuer === issuer && config.genesis_recipient === options.admin],
    ['genesis supply is the intended amount', initial || (config.pending_genesis === '0' && BigInt(config.supply) >= options.genesisUnits)],
    ['no bridge, no fee, default limit', !initial || (config.bridge_minter === null && config.bridge_fee_bps === 0
      && config.treasury === null && config.max_bridge_mint === String(DEFAULT_MAX_BRIDGE_MINT) && config.paused === false)],
  ]);

  if (read(options, token, 'admin') !== entry.controller) {
    call(options, token, options.issuer, 'set_admin', '--new_admin', entry.controller);
    (entry.transactions ??= {}).assetHandover = sent();
    record(options, 'token', entry);
    console.log('Asset handed over to the controller');
  }
  // Locking first would leave an asset that nobody can ever mint.
  if (read(options, token, 'admin') !== entry.controller) refuse('The controller does not administer the asset. The issuer was not locked');
  if (!isLocked(await horizon(options, `/accounts/${issuer}`))) {
    // Setting it again is harmless, and a locked issuer without it could never be given one.
    if ((await horizon(options, `/accounts/${issuer}`)).home_domain !== HOME_DOMAIN) {
      stellar(options, 'tx', 'new', 'set-options', '--source-account', options.issuer, '--home-domain', HOME_DOMAIN);
    }
    if (mustPublish(options)) await checkLive(issuer);
    await confirm(options, 'Next, the issuer account is locked. This cannot be undone.', 'lock');
    stellar(options, 'tx', 'new', 'set-options', '--source-account', options.issuer, '--master-weight', '0');
    (entry.transactions ??= {}).issuerLock = sent();
    record(options, 'token', entry);
    console.log('Issuer locked');
  }

  console.log('\nReading it back from the network');
  const locked = await eventually(async () => {
    const state = await horizon(options, `/accounts/${issuer}`);
    return isLocked(state) && state;
  }, 'The locked issuer');
  const existing = await issued(options, issuer);
  report([
    ['nobody can sign for the issuer', isLocked(locked)],
    ['no XFN existed before the genesis mint, in accounts, claimable balances, pools or contracts', !initial || existing === 0n],
    ['XFN cannot be frozen or taken back', Object.values(locked.flags).every((on) => !on)],
    ['the controller administers the asset', read(options, token, 'admin') === entry.controller],
    ['the asset is XFN with 7 decimals', read(options, token, 'symbol') === 'XFN' && read(options, token, 'decimals') === 7],
    [`home domain is ${HOME_DOMAIN}`, locked.home_domain === HOME_DOMAIN],
  ]);
  // The genesis mint is called later, by anyone. A run after it finds the transaction and adds it to the record.
  const genesis = entry.transactions?.genesis ?? (read(options, entry.controller, 'config').pending_genesis === '0'
    ? await genesisMint(options, issuer, config.genesis_recipient) : null);
  if (genesis) (entry.transactions ??= {}).genesis = genesis;
  if (genesis && !initial) console.log(`  The genesis supply was minted in transaction ${genesis.hash}`);
  record(options, 'token', { ...entry, checkedAt: new Date().toISOString() });
  // What is still to do depends on whether the genesis supply is minted yet.
  const next = [...(genesis || !initial ? [] : [`Give the administrator a trustline to ${asset}`,
    `Call mint_genesis on ${entry.controller}, then run this command again: it adds that transaction to the record`]),
  'Appoint an emergency multisig with set_pauser',
  `Keep https://${HOME_DOMAIN}/.well-known/stellar.toml online for good: the issuer's home domain can never change`];
  console.log(`\nDone. Commit ${path.relative(process.cwd(), options.records)}. Next:
${next.map((step, index) => `  ${index + 1}. ${step}`).join('\n')}
  Anyone can check the result without a key: node deploy/verify.mjs ${options.networkName}`);
}

// ---------------------------------------------------------------- bridge

/** What a new bridge has to know of the bridge it replaces: that bridge's party and the party it was paired with. */
function predecessorOf(options, controller, previous) {
  if (!previous) return null;
  if (previous.controller !== controller) refuse('The previous bridge belongs to another controller, so the new one cannot replace it');
  if (String(previous.remoteChainId) !== options['remote-chain']) refuse('The previous bridge leads to another chain, so the new one cannot replace it');
  const counterpart = read(options, previous.address, 'counterpart');
  if (!counterpart) refuse('The previous bridge was never paired, so nothing can be on its way to it. Remove its entry');
  return { bridge: read(options, previous.address, 'party'), counterpart: counterpart.bridge };
}

async function deployBridge(options) {
  const source = sourceState(options);
  const { token: known, bridge: earlier, previousBridge } = recorded(options);
  if (!known?.checkedAt) refuse('Deploy and check the token first');
  const adminKind = await checkAdmin(options);
  const code = build(options, 'bridge');
  const proof = await attested(options, code, source);
  if (read(options, known.token, 'admin') !== known.controller) refuse('The recorded controller does not administer XFN');
  // A bridge that is already deployed keeps what it was deployed with.
  const predecessor = earlier ? earlier.predecessor ?? null : predecessorOf(options, known.controller, previousBridge);
  console.log('Plan');
  show([
    ['network', `${options.networkName} (chain ${options.network.chainId})`], ['controller', known.controller],
    ['replaces', predecessor ? `0x${predecessor.bridge}, and mints what was burned for it` : 'no bridge'],
    ['administrator', `${options.admin} (${adminKind})`], ['remote chain', options['remote-chain']],
    ['validators A', `${options.validators.quorum_a} of ${options.validators.group_a.map((v) => `0x${v}`).join(', ')}`],
    ['validators B', `${options.validators.quorum_b} of ${options.validators.group_b.map((v) => `0x${v}`).join(', ')}`],
    ['bridge code', `${code.hash}${proof.attestedBuild ? `, attested by GitHub from ${proof.attestedBuild.ref}` : proof.missing ? ', NOT attested by GitHub yet' : ''}`], ['commit', `${source.commit.slice(0, 12)}${source.dirtyTree ? ', with uncommitted changes' : ''}`],
  ]);
  if (!options.broadcast) return console.log('\nNothing was sent. Add --broadcast to deploy.');

  const entry = earlier
    ?? { controller: known.controller, remoteChainId: options['remote-chain'], admin: options.admin, predecessor, ...source, ...proof };
  if (!entry.address) {
    await confirm(options, 'This deploys to the public network.', 'mainnet');
    entry.address = stellar(options, 'contract', 'deploy', '--wasm', code.file, '--source-account', options.deployer, '--',
      '--admin', options.admin, '--controller', known.controller, '--local_chain_id', String(options.network.chainId),
      '--counterpart_chain_id', options['remote-chain'], '--validators', JSON.stringify(options.validators),
      ...(predecessor ? ['--predecessor', JSON.stringify(predecessor)] : []));
    entry.transactions = { bridge: sent() };
    entry.wasmHash = code.hash;
    record(options, 'bridge', entry);
    console.log(`\nBridge deployed at ${entry.address}`);
  }
  console.log('\nReading it back from the network');
  const config = read(options, entry.address, 'config');
  const party = read(options, entry.address, 'party');
  const replaces = read(options, entry.address, 'predecessor');
  report([
    ['its code is exactly this build', stellar(options, 'contract', 'info', 'hash', '--contract-id', entry.address) === code.hash],
    ['administrator is the intended one', config.admin === options.admin],
    ['it uses this controller and token', config.controller === known.controller && config.token === known.token],
    ['it connects the intended chains', String(config.local_chain_id) === String(options.network.chainId)
      && String(config.counterpart_chain_id) === options['remote-chain']],
    ['validators and quorums are the intended ones', same(
      [config.validators.group_a, config.validators.group_b, config.validators.quorum_a, config.validators.quorum_b],
      Object.values(options.validators),
    )],
    ['it replaces the intended bridge, or none', predecessor
      ? replaces?.bridge === predecessor.bridge && replaces.counterpart === predecessor.counterpart : replaces === null],
    ['it is not paired yet', read(options, entry.address, 'counterpart') === null],
  ]);
  record(options, 'bridge', { ...entry, party, checkedAt: new Date().toISOString() });
  if (predecessor) {
    return console.log(`\nDone. Commit ${path.relative(process.cwd(), options.records)}. Next:
  1. Pair this bridge with the new bridge on the other chain with set_counterpart. For the other side, this bridge is 0x${party}
  2. On ${known.controller}, propose BridgeMinter ${entry.address}, and activate it two days later
  3. Mint what was burned for the old bridge with mint_inherited. See "Replacing the bridge" in the README`);
  }
  console.log(`\nDone. Commit ${path.relative(process.cwd(), options.records)}. Next:
  1. On ${known.controller}, propose Chain [${options['remote-chain']}, <type>] and BridgeMinter ${entry.address}
  2. On the other chain's token, propose chain ${options.network.chainId} with type 2 (RAW32), and its own bridge as minter
  3. Two days later, activate all four
  4. Pair each bridge once with set_counterpart / setCounterpart. For the other side, this bridge is 0x${party}`);
}

export async function main(argv) {
  const options = readOptions(argv);
  if (options.help) {
    const text = fs.readFileSync(import.meta.filename, 'utf8').split('\n').slice(1);
    return console.log(text.slice(0, text.findIndex((line) => !line.startsWith('//'))).map((line) => line.slice(3)).join('\n'));
  }
  return options.kind === 'token' ? deployToken(options) : deployBridge(options);
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) {
  main(process.argv.slice(2)).catch((error) => {
    console.error(`\n${redact(error instanceof DeployError || error.code?.startsWith('ERR_PARSE_ARGS') ? error.message : error.stack)}`);
    process.exitCode = 1;
  });
}
