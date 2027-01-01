#!/usr/bin/env node
// Deploys XFN's contracts to Hedera and checks the result. See "Deploy" in ../README.md.
//
//   node deploy/wallet.mjs                                   make the account that pays, once
//   node deploy/deploy.mjs controller testnet                check everything, send nothing
//   node deploy/deploy.mjs controller testnet --broadcast    deploy, associate, mint the genesis supply and set
//                                                            the token's metadata field
//   node deploy/deploy.mjs bridge testnet --remote-chain 11155111 \
//     --validators-a 0x...,0x... --quorum-a 2 --validators-b 0x...,0x... --quorum-b 2
//   For a bridge that replaces another, add --predecessor and --predecessor-counterpart; see "Replacing the bridge".
//
// Nothing here can be undone on chain: the token, its cap, the keys it lacks and the genesis amount are permanent.
// So the script only plans unless given --broadcast, refuses to deploy a second time by accident, and afterwards
// reads every permanent setting back from the network instead of trusting that it was sent.
//
// The account that pays is the one in .env next to this script, which `node deploy/wallet.mjs` makes. Without
// --admin it is also the administrator, and then the script associates it with the token and mints the genesis
// supply. With --account or --keystore, Foundry signs with an encrypted keystore instead and the script never
// sees a key. It needs Foundry and Node.js 22+; run `npm ci` once.
//
// The token's admin key is the key of the account that pays: the network takes no other. The script then sets the
// token's metadata field with it. --token-admin-key none creates the token without an admin key; with a keystore,
// --token-admin-key names the deployer's compressed public key. Moving and removing the key is token-admin.mjs.
//
// Other options: --genesis <XFN>, --replace (deploy again on a network that has a record), --check <address> (check
// and record a contract that exists, sending nothing), --controller <address> (for a bridge), --verify (publish the
// source), --records FILE. HEDERA_RPC_URL and HEDERA_MIRROR_URL choose other endpoints.
import child from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline/promises';
import { parseArgs } from 'node:util';
import { Contract, ContractFactory, JsonRpcProvider, SigningKey, Wallet } from 'ethers';
import { METADATA_URL, checkLive, checkLocal } from './metadata.mjs';
import { readWallet } from './wallet.mjs';

const PROJECT = path.resolve(import.meta.dirname, '..');
const REPOSITORY = path.resolve(PROJECT, '../..');
const RECORDS = path.join(import.meta.dirname, 'deployments.json');

export const NETWORKS = {
  mainnet: { chainId: 295, rpc: 'https://mainnet.hashio.io/api', mirror: 'https://mainnet.mirrornode.hedera.com' },
  testnet: { chainId: 296, rpc: 'https://testnet.hashio.io/api', mirror: 'https://testnet.mirrornode.hedera.com' },
  // For deploy.test.mjs, whose mock of the token service needs more gas than the real one.
  local: { chainId: 298, rpc: 'http://127.0.0.1:8545', mirror: 'http://127.0.0.1:5551', controllerGas: 9_000_000 },
};

// The same limits as integration/live.mjs, which proves them on a real node.
const GAS = { controller: 5_500_000, bridge: 7_500_000 };
const CONTRACTS = { controller: 'FortisNetTokenController', bridge: 'InterledgerBridgeHedera' };
const UNIT = 1_000_000n;
const MAX_SUPPLY = 2_000_000_000n; // whole XFN
const DEFAULT_GENESIS = '10000000'; // whole XFN
const ZERO = `0x${'0'.repeat(40)}`;
// 1 USD plus the 20% that Hedera adds for creating a token from a contract.
const CREATION_FEE_CENTS = 120;
const MAX_VALIDATORS = 32;

export class DeployError extends Error {}
const NO_PARTY = `0x${'0'.repeat(64)}`;
const refuse = (message) => { throw new DeployError(message); };
const same = (a, b) => String(a).toLowerCase() === String(b).toLowerCase();
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// ---------------------------------------------------------------- input

/**
 * Reads and checks the command line. Returns the options with the network, the administrator, the deployer, the
 * genesis amount in base units, the token's admin key and, for a bridge, its validators and predecessor. Refuses
 * anything unclear. XFN_DEPLOY_ENV names another file than deploy/.env, for the tests.
 */
export function readOptions(argv, wallet = () => readWallet(process.env.XFN_DEPLOY_ENV || undefined)) {
  const { values, positionals } = parseArgs({
    args: argv, allowPositionals: true, strict: true,
    options: {
      admin: { type: 'string' }, genesis: { type: 'string', default: DEFAULT_GENESIS }, 'token-admin-key': { type: 'string' },
      controller: { type: 'string' }, 'remote-chain': { type: 'string' },
      'validators-a': { type: 'string' }, 'validators-b': { type: 'string' },
      'quorum-a': { type: 'string' }, 'quorum-b': { type: 'string' },
      predecessor: { type: 'string' }, 'predecessor-counterpart': { type: 'string' },
      account: { type: 'string' }, keystore: { type: 'string' }, 'password-file': { type: 'string' },
      deployer: { type: 'string' }, check: { type: 'string' }, records: { type: 'string', default: RECORDS },
      broadcast: { type: 'boolean', default: false }, verify: { type: 'boolean', default: false },
      replace: { type: 'boolean', default: false },
      help: { type: 'boolean', default: false },
    },
  });
  if (values.help) return { help: true };
  const [kind, networkName, ...rest] = positionals;
  if (!Object.hasOwn(CONTRACTS, kind ?? '') || !Object.hasOwn(NETWORKS, networkName ?? '') || rest.length) {
    refuse('Usage: deploy.mjs <controller|bridge> <testnet|mainnet> [--admin <address>] [options]');
  }
  // The account of .env pays, unless Foundry signs with a keystore. It also administers, unless another is named.
  const usesKeystore = Boolean(values.account || values.keystore);
  let own;
  try { own = usesKeystore && values.admin ? undefined : wallet(); } catch (error) { refuse(error.message); }
  values.admin ??= own?.address;
  if (!values.admin) refuse('Name the administrator with --admin, or make an account first: node deploy/wallet.mjs');
  const address = (name, value) => {
    if (!/^0x[0-9a-fA-F]{40}$/.test(value ?? '') || same(value, ZERO)) refuse(`--${name} must be a non-zero EVM address`);
    return value;
  };
  const options = { ...values, kind, networkName, network: NETWORKS[networkName], admin: address('admin', values.admin) };
  for (const name of ['controller', 'check', 'deployer']) if (values[name]) address(name, values[name]);
  if (values.check && values.broadcast) refuse('--check inspects a contract that is already deployed; drop --broadcast');
  if (values.account && values.keystore) refuse('Give --account or --keystore, not both');
  if (values.broadcast && !usesKeystore && !own) refuse('--broadcast needs the account of deploy/.env (node deploy/wallet.mjs), or --account, or --keystore');
  if (!usesKeystore && own) {
    options.wallet = own;
    options.deployer ??= own.address;
  }
  if (values.account && !/^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,62}$/.test(values.account)) refuse('--account must be a Foundry keystore name');

  if (kind === 'controller') {
    if (!/^\d+$/.test(values.genesis) || BigInt(values.genesis) > MAX_SUPPLY) {
      refuse(`--genesis is in whole XFN, from 0 to ${MAX_SUPPLY}`);
    }
    options.genesisUnits = BigInt(values.genesis) * UNIT;
    // The token's admin key is the deployer's own compressed public key: the network takes no other. The account
    // of .env gives its own. With a keystore the script never sees the key, so it has to be named, or "none".
    const named = values['token-admin-key'];
    if (named === 'none') options.tokenAdminKey = '0x';
    else if (named !== undefined) {
      if (!/^0x0[23][0-9a-fA-F]{64}$/.test(named)) refuse('--token-admin-key is the deployer\'s compressed public key (0x02 or 0x03 and 32 bytes), or "none"');
      options.tokenAdminKey = named.toLowerCase();
    } else if (options.wallet) options.tokenAdminKey = SigningKey.computePublicKey(options.wallet.key, true).toLowerCase();
    // A contract that is only checked may have had its admin key moved or removed since: left unchecked if not named.
    else if (!values.check) refuse('Give --token-admin-key: the deployer\'s compressed public key, or "none" for a token without an admin key. Only the account of deploy/.env gives its own');
    if (options.wallet && named && named !== 'none' && options.tokenAdminKey !== SigningKey.computePublicKey(options.wallet.key, true).toLowerCase()) {
      refuse('--token-admin-key is not the key of deploy/.env: the network would refuse the token');
    }
    return options;
  }
  if (!/^[1-9]\d*$/.test(values['remote-chain'] ?? '') || BigInt(values['remote-chain']) >= 2n ** 64n) {
    refuse('--remote-chain must be the chain ID of the other side');
  }
  options.remoteChain = values['remote-chain'];
  if (options.remoteChain === String(options.network.chainId)) refuse('--remote-chain is this same chain');
  options.groupA = (values['validators-a'] ?? '').split(',').filter(Boolean).map((v) => address('validators-a', v.trim()));
  options.groupB = (values['validators-b'] ?? '').split(',').filter(Boolean).map((v) => address('validators-b', v.trim()));
  const all = [...options.groupA, ...options.groupB].map((v) => v.toLowerCase());
  if (new Set(all).size !== all.length) refuse('A validator is listed twice; the two groups must not overlap');
  for (const [group, name] of [[options.groupA, 'a'], [options.groupB, 'b']]) {
    const quorum = values[`quorum-${name}`];
    if (!group.length || group.length > MAX_VALIDATORS) refuse(`--validators-${name} needs 1 to ${MAX_VALIDATORS} addresses`);
    if (!/^[1-9]\d*$/.test(quorum ?? '') || Number(quorum) > group.length) refuse(`--quorum-${name} must be from 1 to ${group.length}`);
  }
  options.quorumA = values['quorum-a'];
  options.quorumB = values['quorum-b'];
  // The bridge this one replaces and the bridge that one was paired with, as 32-byte parties. Both or neither.
  for (const name of ['predecessor', 'predecessor-counterpart']) {
    if (values[name] !== undefined && (!/^0x[0-9a-fA-F]{64}$/.test(values[name]) || same(values[name], NO_PARTY))) {
      refuse(`--${name} must be a non-zero 32-byte value`);
    }
  }
  if (!values.predecessor !== !values['predecessor-counterpart']) {
    refuse('--predecessor and --predecessor-counterpart go together');
  }
  if (values.predecessor && !/^0x0{24}/.test(values.predecessor)) {
    refuse('--predecessor is a bridge on Hedera: its EVM address, left-padded to 32 bytes');
  }
  options.predecessor = (values.predecessor ?? NO_PARTY).toLowerCase();
  options.predecessorCounterpart = (values['predecessor-counterpart'] ?? NO_PARTY).toLowerCase();
  return options;
}

// ---------------------------------------------------------------- pure checks, tested on their own

/** Contract number in a protobuf-encoded `Key { contractID }` as the mirror node reports it, or null. */
export function contractKeyNumber(key) {
  if (key?._type !== 'ProtobufEncoded') return null;
  const bytes = Buffer.from(key.key, 'hex');
  // Field 1 (contractID), its length, then field 3 (contractNum). Zero shard and realm are omitted.
  // Field 8 would be a delegatable key, which is weaker and must not be accepted as this one.
  if (bytes.length < 4 || bytes[0] !== 0x0a || bytes[1] !== bytes.length - 2 || bytes[2] !== 0x18) return null;
  let number = 0n;
  for (let i = 3; i < bytes.length; i++) {
    number |= BigInt(bytes[i] & 0x7f) << BigInt(7 * (i - 3));
    if (!(bytes[i] & 0x80)) return i === bytes.length - 1 ? number : null;
  }
  return null;
}

/** Whether on-chain code is this build's code. Immutable values are zero in the build, so they are skipped. */
export function sameCode(onChain, artifact) {
  const actual = Buffer.from(onChain.slice(2), 'hex');
  const expected = Buffer.from(artifact.deployedBytecode.object.slice(2), 'hex');
  if (actual.length === 0 || actual.length !== expected.length) return false;
  for (const places of Object.values(artifact.deployedBytecode.immutableReferences ?? {})) {
    for (const { start, length } of places) actual.fill(0, start, start + length);
  }
  return actual.equals(expected);
}

/** HBAR to send with the token creation: twice the fee, because the exchange rate moves. The rest returns. */
export function creationHbar({ cent_equivalent: cents, hbar_equivalent: hbar }) {
  if (!(cents > 0 && hbar > 0)) refuse('The mirror node returned no usable HBAR exchange rate');
  return Math.ceil((2 * CREATION_FEE_CENTS * hbar) / cents);
}

/**
 * Everything about the native token that nobody but the holder of its admin key can change, and nobody at all once
 * that key is removed. Returns [label, passed] pairs. `adminKey` is the compressed public key the token was created
 * with, "0x" if it was created without one, and undefined to leave the admin key unchecked: it may have been moved
 * or removed since.
 */
export function tokenChecks(token, controllerId, adminKey) {
  const number = BigInt(controllerId.split('.')[2]);
  const absent = ['kyc_key', 'freeze_key', 'wipe_key', 'pause_key', 'metadata_key'];
  const admin = adminKey === undefined ? []
    : [adminKey === '0x' ? ['no admin key: nobody can change the token', token.admin_key === null]
      : ['the admin key is the deployer\'s', token.admin_key?._type === 'ECDSA_SECP256K1'
        && String(token.admin_key.key).toLowerCase() === adminKey.slice(2)]];
  return [
    ['token is FortisNet Token, XFN, 6 decimals',
      token.name === 'FortisNet Token' && token.symbol === 'XFN' && String(token.decimals) === '6'],
    ['network enforces a 2,000,000,000 XFN cap',
      token.supply_type === 'FINITE' && String(token.max_supply) === String(MAX_SUPPLY * UNIT)],
    ['no KYC, freeze, wipe, pause or metadata key', absent.every((key) => token[key] === null)],
    ...admin,
    ['the supply key is the controller\'s alone', contractKeyNumber(token.supply_key) === number],
    ['no transfer fee, and no key that could add one', token.fee_schedule_key === null
      && !token.custom_fees?.fixed_fees?.length && !token.custom_fees?.fractional_fees?.length],
    ['the memo links to the metadata', token.memo === METADATA_URL],
    ['the controller is the treasury account', token.treasury_account_id === controllerId],
    ['the token is not deleted', token.deleted === false],
  ];
}

// ---------------------------------------------------------------- Foundry, RPC and mirror node

const rpcUrl = (network) => process.env.HEDERA_RPC_URL || network.rpc;
const mirrorUrl = (network) => process.env.HEDERA_MIRROR_URL || network.mirror;
// A private endpoint can contain an API key.
const redact = (text) => [process.env.HEDERA_RPC_URL, process.env.HEDERA_MIRROR_URL].filter(Boolean)
  .reduce((result, url) => result.replaceAll(url, '[endpoint]'), String(text));

function run(command, args, { network, prompt = false } = {}) {
  // Foundry gets only what it needs, so no FOUNDRY_* or ETH_* variable can change the build or the signer.
  const env = {};
  for (const name of ['HOME', 'PATH', 'TMPDIR', 'TERM', 'LANG']) if (process.env[name]) env[name] = process.env[name];
  if (network) env.ETH_RPC_URL = rpcUrl(network);
  const result = child.spawnSync(command, args, {
    cwd: PROJECT, env, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024,
    stdio: [prompt ? 'inherit' : 'ignore', 'pipe', prompt ? 'inherit' : 'pipe'],
  });
  if (result.error) refuse(`Could not run ${command}: ${result.error.message}`);
  if (result.status !== 0) refuse(redact(`${command} ${args[0]} failed\n${result.stderr ?? ''}${result.stdout}`.trim()));
  return result.stdout.trim();
}

/** One JSON-RPC call to the relay. Refuses with the relay's own message, without any private endpoint in it. */
export async function rpc(network, method, params = []) {
  const response = await fetch(rpcUrl(network), {
    method: 'POST', headers: { 'content-type': 'application/json' }, signal: AbortSignal.timeout(20_000),
    body: JSON.stringify({ jsonrpc: '2.0', id: 1, method, params }),
  });
  const body = await response.json();
  if (body.error) refuse(redact(`${method}: ${body.error.message}`));
  return body.result;
}

/** GET from the mirror node; null when it does not know the entity. */
export async function mirror(network, route) {
  const response = await fetch(`${mirrorUrl(network)}/api/v1/${route}`, { signal: AbortSignal.timeout(20_000) });
  if (response.status === 404) return null;
  if (!response.ok) refuse(`The mirror node answered HTTP ${response.status}`);
  return response.json();
}

/** The mirror node runs a few seconds behind consensus. */
async function eventually(read, what) {
  for (let attempt = 0; attempt < 30; attempt++) {
    const value = await read();
    if (value) return value;
    await sleep(2_000);
  }
  return refuse(`${what} did not appear within a minute`);
}

/** Reads a contract with `cast call`. Returns the decoded values as a list. */
export const view = (network, to, signature, ...args) =>
  JSON.parse(run('cast', ['call', to, signature, ...args, '--json'], { network }));
/** The build of a contract: its ABI, bytecode and metadata. Run `forge build` first. */
export const artifactOf = (name) => JSON.parse(fs.readFileSync(path.join(PROJECT, 'out', `${name}.sol`, `${name}.json`), 'utf8'));
const tokenIdOf = (address) => `0.0.${BigInt(address)}`;

// ---------------------------------------------------------------- records

/** The deployment records, by network; empty when there is no file yet. */
export const readRecords = (file) => (fs.existsSync(file) ? JSON.parse(fs.readFileSync(file, 'utf8')) : {});

/** Stores `entry`, keeping an entry it replaces under `previous`. */
function record(options, entry, { replaces = false } = {}) {
  const records = readRecords(options.records);
  const network = (records[options.networkName] ??= { chainId: options.network.chainId });
  const old = network[options.kind];
  // A pending entry that is replaced never became a contract.
  if (replaces && old && old.status !== 'pending') (network.previous ??= []).push({ kind: options.kind, ...old });
  network[options.kind] = entry;
  const temporary = `${options.records}.tmp`;
  fs.writeFileSync(temporary, `${JSON.stringify(records, null, 2)}\n`);
  fs.renameSync(temporary, options.records);
}

/** The commit the sources are at, and whether anything the contracts are built from differs from it. */
function sourceState() {
  const git = (...args) => run('git', ['-C', REPOSITORY, ...args]);
  const changed = git('status', '--porcelain', '--', 'token/hedera', 'token/evm/src', 'token/evm/lib',
    ':!token/hedera/deploy/deployments.json');
  return { commit: git('rev-parse', 'HEAD'), dirtyTree: changed !== '' };
}

// ---------------------------------------------------------------- before

/**
 * Everything that can be checked before sending: the network, an earlier deployment, the administrator's account,
 * the metadata, the build, and what it costs at most. Sends nothing. Returns the plan.
 */
async function preflight(options) {
  const { network, networkName, kind } = options;
  for (const folder of [PROJECT, REPOSITORY]) {
    if (fs.existsSync(path.join(folder, '.env'))) refuse(`Foundry would read ${path.join(folder, '.env')}; move it away first`);
  }
  const chainId = Number(await rpc(network, 'eth_chainId'));
  if (chainId !== network.chainId) refuse(`The RPC endpoint is chain ${chainId}, not ${networkName} (${network.chainId})`);

  const source = sourceState();
  if (networkName === 'mainnet' && source.dirtyTree && !options.check) {
    refuse('Commit the contract sources first, so the deployed code can be traced to a commit');
  }
  const existing = readRecords(options.records)[networkName]?.[kind];
  if (existing && !options.replace && !options.check) {
    refuse(existing.status === 'pending'
      ? `An earlier ${kind} deployment may have gone through. Look up the deployer on HashScan. If a contract was ` +
        'created, run this again with --check <address>. If not, use --replace.'
      : `${networkName} already has a ${kind} at ${existing.address}. Another one would be a separate ` +
        `${kind === 'controller' ? 'token' : 'bridge'}. Use --replace if that is intended.`);
  }

  // Minting to an address that is not the account's own fails, so an administrator named by the wrong
  // form of its address could never receive the genesis supply.
  const admin = await mirror(network, `accounts/${options.admin}`);
  if (!admin || admin.deleted) refuse('The administrator has no Hedera account at that address yet');
  if (!same(admin.evm_address, options.admin)) refuse(`Use the administrator's own EVM address, ${admin.evm_address}`);
  const adminIsContract = (await rpc(network, 'eth_getCode', [options.admin, 'latest'])).length > 2;

  // The token's link to its metadata is there from creation and permanent once the admin key is removed, so what it
  // points to has to be right before the token exists.
  if (kind === 'controller') {
    try { checkLocal(); } catch (error) { refuse(error.message); }
    if (networkName === 'mainnet' && options.broadcast) {
      const problems = await checkLive();
      if (problems.length) refuse(`The published metadata is not ready:\n  ${problems.join('\n  ')}`);
    }
  }

  run('forge', ['build', 'src']);
  const plan = { source, adminIsContract, gas: (kind === 'controller' && network.controllerGas) || GAS[kind], hbar: 0 };
  if (kind === 'controller') {
    plan.args = [options.admin, String(options.genesisUnits), options.tokenAdminKey];
    plan.hbar = creationHbar((await mirror(network, 'network/exchangerate')).current_rate);
  } else {
    const recorded = readRecords(options.records)[networkName]?.controller;
    if (!options.controller && recorded?.status !== 'checked') refuse('Deploy and check the controller first, or pass --controller');
    plan.controller = options.controller ?? recorded.address;
    // A wrong address here would be permanent, so prove it controls the token before using it.
    await report(await inspectToken(network, plan.controller));
    plan.args = [options.admin, plan.controller, options.remoteChain,
      `([${options.groupA}],[${options.groupB}],${options.quorumA},${options.quorumB})`,
      options.predecessor, options.predecessorCounterpart];
  }
  const gasPrice = BigInt(await rpc(network, 'eth_gasPrice'));
  // JSON-RPC uses 18 decimals for HBAR.
  plan.maximumCost = BigInt(plan.hbar) * 10n ** 18n + BigInt(plan.gas) * gasPrice;
  if (options.deployer) {
    const balance = BigInt(await rpc(network, 'eth_getBalance', [options.deployer, 'latest']));
    // Said after the plan is shown, so that the plan tells how much to send.
    if (balance < plan.maximumCost) plan.shortfall = `The deployer ${options.deployer} needs ${hbar(plan.maximumCost)} HBAR and has ${hbar(balance)}`;
  }
  return plan;
}

/** HBAR with two decimals, from the relay's 18-decimal unit. */
export const hbar = (wei) => (Number(wei / 10n ** 14n) / 10_000).toFixed(2);

/** Shows what would be sent, or for --check what is expected, row by row. */
function printPlan(options, plan) {
  const rows = [
    ['network', `${options.networkName} (chain ${options.network.chainId})`],
    ['contract', CONTRACTS[options.kind]],
    ['commit', `${plan.source.commit.slice(0, 12)}${plan.source.dirtyTree ? ', with uncommitted changes' : ''}`],
    ['pays', options.wallet ? options.wallet.address : options.deployer ?? 'the Foundry keystore'],
    ['administrator', `${options.admin} (${plan.adminIsContract ? 'contract' : 'single key'}${
      options.wallet && same(options.admin, options.wallet.address) ? ', the account that pays' : ''})`],
  ];
  if (options.kind === 'controller') {
    rows.push(['genesis supply', `${BigInt(options.genesis).toLocaleString('en-US')} XFN to the administrator, permanent`],
      ['metadata', `${METADATA_URL}, in the memo and the metadata field`],
      ['token admin key', options.tokenAdminKey === '0x' ? 'none: nobody can ever change the token'
        : `${options.tokenAdminKey}, the deployer's: can change the token until it is removed`]);
  } else {
    rows.push(['controller', plan.controller], ['remote chain', options.remoteChain],
      ['validators A', `${options.quorumA} of ${options.groupA.join(', ')}`],
      ['validators B', `${options.quorumB} of ${options.groupB.join(', ')}`]);
    if (!same(options.predecessor, NO_PARTY)) {
      rows.push(['replaces', `${options.predecessor}, permanent`], ['paired with', options.predecessorCounterpart]);
    }
  }
  if (!options.check) rows.push(['at most', `${hbar(plan.maximumCost)} HBAR, unused creation fee returned`]);
  for (const [name, value] of rows) console.log(`  ${name.padEnd(15)} ${value}`);
}

// ---------------------------------------------------------------- after

/** Prints each check and refuses if any failed. */
export async function report({ checks }) {
  for (const [label, passed] of checks) console.log(`  ${passed ? 'ok  ' : 'FAIL'} ${label}`);
  if (checks.some(([, passed]) => !passed)) refuse('The deployed contract is not what was intended. Do not use it.');
}

/**
 * Reads the controller's token from the mirror node and checks it with `tokenChecks`. `adminKey` as there. Waits
 * for the mirror node, which runs a few seconds behind.
 */
export async function inspectToken(network, controller, adminKey) {
  const contract = await eventually(() => mirror(network, `contracts/${controller}`), 'The controller');
  const [token] = view(network, controller, 'token()(address)');
  const entity = await eventually(() => mirror(network, `tokens/${tokenIdOf(token)}`), 'The token');
  return { token, tokenId: entity.token_id, entity, contract, checks: tokenChecks(entity, contract.contract_id, adminKey) };
}

/** Whether nobody holds a key that could delete or replace the contract. */
export const hasNoOutsideKey = (contract) =>
  contract.admin_key === null || contractKeyNumber(contract.admin_key) === BigInt(contract.contract_id.split('.')[2]);

/**
 * Reads a deployed contract back from the network and compares it with what was intended: its code and its
 * administrator; for the controller the token, the genesis supply, a bridge fee of zero and no bridge appointed; for
 * the bridge its controller and token, its chains, its validators and quorums, and the bridge it replaces. Returns
 * the checks and the details that go into the records.
 */
export async function inspect(options, plan, address) {
  const { network } = options;
  const code = await eventually(async () => {
    const found = await rpc(network, 'eth_getCode', [address, 'latest']);
    return found.length > 2 && found;
  }, 'The contract');
  const checks = [['code is exactly this build', sameCode(code, artifactOf(CONTRACTS[options.kind]))]];
  // Calling a different contract below would only produce confusing errors.
  if (!checks[0][1]) return { checks };
  const read = (signature, ...args) => view(network, address, signature, ...args);
  checks.push(['administrator is the intended one', same(read('defaultAdmin()(address)')[0], options.admin)]);

  if (options.kind === 'controller') {
    const { token, tokenId, entity, contract, checks: found } = await inspectToken(network, address, options.tokenAdminKey);
    const pending = BigInt(read('pendingGenesisSupply()(uint256)')[0]);
    const minted = pending === 0n && options.genesisUnits !== 0n;
    checks.push(
      ['nobody holds a key to the controller', hasNoOutsideKey(contract)],
      ...found,
      ['genesis goes to the administrator', same(read('genesisRecipient()(address)')[0], options.admin)],
      [minted ? 'genesis supply is already minted' : 'genesis supply is the intended amount, not minted yet',
        minted ? BigInt(entity.total_supply) === options.genesisUnits
          : pending === options.genesisUnits && BigInt(entity.total_supply) === 0n],
      ['the bridge fee is zero', BigInt(read('getBridgeFee()(uint256)')[0]) === 0n],
      ['no bridge can mint yet', same(read('getBridgeMinter()(address)')[0], ZERO)],
    );
    return { checks, details: { token, tokenId, contractId: contract.contract_id, genesisSupply: String(options.genesisUnits), tokenAdminKey: options.tokenAdminKey === '0x' ? null : options.tokenAdminKey } };
  }

  const contract = await eventually(() => mirror(network, `contracts/${address}`), 'The bridge');
  const [token] = view(network, plan.controller, 'token()(address)');
  const tokenId = tokenIdOf(token);
  const held = await mirror(network, `accounts/${contract.contract_id}/tokens?token.id=${tokenId}`);
  const [groupA, groupB] = read('validators()(address[],address[])');
  const list = (value) => (Array.isArray(value) ? value : value.replace(/[[\]\s]/g, '').split(',')).join().toLowerCase();
  checks.push(
    ['nobody holds a key to the bridge', hasNoOutsideKey(contract)],
    ['bridge uses this controller and token',
      same(read('controller()(address)')[0], plan.controller) && same(read('token()(address)')[0], token)],
    ['bridge connects the intended chains',
      BigInt(read('localChainId()(uint256)')[0]) === BigInt(network.chainId)
        && BigInt(read('counterpartChainId()(uint256)')[0]) === BigInt(options.remoteChain)],
    ['validator groups are the intended ones',
      list(groupA) === list(options.groupA) && list(groupB) === list(options.groupB)],
    ['signature quorums are the intended ones',
      String(read('quorumA()(uint256)')[0]) === options.quorumA && String(read('quorumB()(uint256)')[0]) === options.quorumB],
    [same(options.predecessor, NO_PARTY) ? 'bridge replaces no other' : 'bridge replaces the intended one',
      same(read('predecessor()(bytes32)')[0], options.predecessor)
        && same(read('predecessorCounterpart()(bytes32)')[0], options.predecessorCounterpart)],
    ['bridge is associated with the token', Boolean(held?.tokens?.length)],
    ['bridge is not paired yet', /^0x0{64}$/.test(read('counterpartBridge()(bytes32)')[0])],
  );
  const replaced = same(options.predecessor, NO_PARTY) ? {}
    : { predecessor: options.predecessor, predecessorCounterpart: options.predecessorCounterpart };
  return {
    checks,
    details: { controller: plan.controller, contractId: contract.contract_id, remoteChainId: options.remoteChain, ...replaced },
  };
}

// ---------------------------------------------------------------- deployment

/**
 * A signer for the account of .env. Legacy transactions at the network's gas price, which every relay accepts. The
 * nonce is counted here: the client library remembers an answer for a moment, and would use one nonce twice.
 */
async function signerOf(options) {
  const provider = new JsonRpcProvider(rpcUrl(options.network), options.network.chainId, { staticNetwork: true });
  const gasPrice = BigInt(await rpc(options.network, 'eth_gasPrice'));
  let nonce = Number(await rpc(options.network, 'eth_getTransactionCount', [options.wallet.address, 'latest']));
  return { signer: new Wallet(options.wallet.key, provider), next: () => ({ type: 0, gasPrice, nonce: nonce++ }) };
}

/** Deploys with the key of .env. Returns the contract's address and the transaction. */
async function broadcastWithWallet(options, plan) {
  const artifact = artifactOf(CONTRACTS[options.kind]);
  const { signer, next } = await signerOf(options);
  const args = options.kind === 'controller' ? [options.admin, options.genesisUnits, options.tokenAdminKey]
    : [options.admin, plan.controller, options.remoteChain,
      [options.groupA, options.groupB, options.quorumA, options.quorumB], options.predecessor, options.predecessorCounterpart];
  const contract = await new ContractFactory(artifact.abi, artifact.bytecode.object, signer)
    .deploy(...args, { ...next(), gasLimit: plan.gas, value: BigInt(plan.hbar) * 10n ** 18n });
  const receipt = await contract.deploymentTransaction().wait();
  return { address: await contract.getAddress(), txHash: receipt.hash };
}

/**
 * Associates the administrator with the token and mints the genesis supply, when the administrator is the account
 * of .env. Each step looks at the network first, so a run that was interrupted is finished by running it again.
 */
async function finishGenesis(options, address, details) {
  const { network } = options;
  const pending = () => BigInt(view(network, address, 'pendingGenesisSupply()(uint256)')[0]);
  if (!options.wallet || !same(options.admin, options.wallet.address) || pending() === 0n) return {};
  const { signer, next } = await signerOf(options);
  const held = await mirror(network, `accounts/${options.admin}/tokens?token.id=${details.tokenId}`);
  const sent = {};
  if (!held?.tokens?.length) {
    // HIP-719: the token's own address lets the caller associate itself.
    const token = new Contract(details.token, ['function associate() returns (int64)'], signer);
    sent.associateTransaction = (await (await token.associate({ ...next(), gasLimit: 1_000_000 })).wait()).hash;
  }
  const controller = new Contract(address, ['function mintGenesis()'], signer);
  sent.genesisTransaction = (await (await controller.mintGenesis({ ...next(), gasLimit: 1_000_000 })).wait()).hash;
  if (pending() !== 0n) refuse('The genesis supply was not minted');
  return sent;
}

/**
 * Sets the token's metadata field, which a contract cannot do, with the admin key of .env. Looks at the network
 * first, so it is safe to run again. Returns nothing where it does not apply: no admin key, a keystore, or the
 * local test chain, which has no native transactions.
 */
async function finishMetadata(options, details) {
  if (!options.wallet || options.tokenAdminKey === '0x' || options.networkName === 'local') return {};
  const { clientOf, metadataOf, setTokenMetadata } = await import('./token-admin.mjs');
  const read = () => mirror(options.network, `tokens/${details.tokenId}`);
  if (metadataOf(await read()) === METADATA_URL) return {};
  const { client, key } = await clientOf(options.networkName, options.wallet);
  try {
    const sent = await setTokenMetadata(client, details.tokenId, key);
    if (sent.status !== 'SUCCESS') refuse(`Setting the metadata field ended as ${sent.status} in ${sent.id}`);
    await eventually(async () => metadataOf(await read()) === METADATA_URL, 'The metadata field');
    return { metadataTransaction: sent.id };
  } finally { client.close(); }
}

/** Deploys with `forge create` and an encrypted keystore, whose password Foundry asks for. */
function broadcast(options, plan) {
  const name = CONTRACTS[options.kind];
  const signer = options.account ? ['--account', options.account] : ['--keystore', path.resolve(options.keystore)];
  if (options['password-file']) signer.push('--password-file', path.resolve(options['password-file']));
  const output = run('forge', ['create', `src/${name}.sol:${name}`, ...signer, '--broadcast', '--json',
    '--gas-limit', String(plan.gas), ...(plan.hbar ? ['--value', `${plan.hbar}ether`] : []),
    '--constructor-args', ...plan.args], { network: options.network, prompt: true });
  const result = JSON.parse(output.slice(output.indexOf('{')));
  return { address: result.deployedTo, txHash: result.transactionHash };
}

/** On mainnet, asks for the word "mainnet" in the terminal. Refuses without a terminal. */
async function confirmMainnet(options) {
  if (options.networkName !== 'mainnet') return;
  if (!process.stdin.isTTY) refuse('A mainnet deployment has to be confirmed in a terminal');
  const terminal = readline.createInterface({ input: process.stdin, output: process.stdout });
  const answer = await terminal.question('\nThis is permanent. Type mainnet to deploy: ');
  terminal.close();
  if (answer.trim() !== 'mainnet') refuse('Not confirmed; nothing was sent');
}

/** Publishes the source on sourcify.dev, which HashScan reads. */
async function verifySource(options, address, txHash) {
  const name = CONTRACTS[options.kind];
  const input = run('forge', ['verify-contract', address, `src/${name}.sol:${name}`,
    '--chain-id', String(options.network.chainId), '--show-standard-json-input']);
  const api = 'https://sourcify.dev/server/v2/verify';
  const response = await fetch(`${api}/${options.network.chainId}/${address}`, {
    method: 'POST', headers: { 'content-type': 'application/json' }, signal: AbortSignal.timeout(60_000),
    body: JSON.stringify({
      stdJsonInput: JSON.parse(input), compilerVersion: artifactOf(name).metadata.compiler.version,
      contractIdentifier: `src/${name}.sol:${name}`, ...(txHash ? { creationTransactionHash: txHash } : {}),
    }),
  });
  if (response.status === 409) return console.log('  ok   source is already verified');
  const { verificationId } = await response.json();
  if (!verificationId) refuse(`Sourcify refused the source (HTTP ${response.status})`);
  const job = await eventually(async () => {
    const state = await (await fetch(`${api}/${verificationId}`, { signal: AbortSignal.timeout(30_000) })).json();
    return state.isJobCompleted && state;
  }, 'The Sourcify result');
  if (!job.contract?.match) refuse('Sourcify could not match the source');
  return console.log(`  ok   source verified (${job.contract.match})`);
}

/** What is left to do by hand after this deployment, as lines to print. */
function nextSteps(options, address, details) {
  if (options.kind === 'controller') {
    const minted = BigInt(view(options.network, address, 'pendingGenesisSupply()(uint256)')[0]) === 0n;
    return [
      ...(minted ? [] : [
        `Associate the administrator with the token: call associate() on ${details.token}`,
        `Mint the genesis supply: call mintGenesis() on ${address}`,
      ]),
      ...(options.adminIsSingleKey ? ['Hand the administration over to a multisig: beginDefaultAdminTransfer, then acceptDefaultAdminTransfer two days later'] : []),
      'Grant BRIDGE_MINTER_PAUSE_ROLE to an emergency account, then revoke it from the administrator',
      ...(options.tokenAdminKey === '0x' ? [] : [
        `See that the token's metadata field is set, and set it if not: node deploy/token-admin.mjs metadata ${options.networkName} --broadcast`,
        `Move the token's admin key to a multisig: node deploy/token-admin.mjs handover ${options.networkName} --keys ... --threshold 2 --broadcast`,
        `Remove the admin key when the token needs no more repair: node deploy/token-admin.mjs remove ${options.networkName} --broadcast`,
      ]),
      `Give the controller HBAR for 20 years of renewals: node deploy/renewal.mjs ${options.networkName} --broadcast`,
    ];
  }
  const chain = options.network.chainId;
  return [
    `On the controller, propose the other chain and this bridge: proposeChain(${options.remoteChain}, <type>), proposeBridgeMinter(${address})`,
    `On the other chain's token: proposeChain(${chain}, 1), proposeBridgeMinter(<its bridge>)`,
    'Two days later, call activateChain and activateBridgeMinter on both sides',
    'If the other side is the hub: open its route with proposeRoute and activateRoute instead of deploying a bridge '
      + 'there, and declare Hedera\'s genesis supply in it once, as limits.addedSupply',
    'Pair each bridge once, with setCounterpart(bridge, token). For the other side, Hedera is ' +
      `(0x${address.slice(2).toLowerCase().padStart(64, '0')}, 0x${view(options.network, address, 'token()(address)')[0].slice(2).toLowerCase().padStart(64, '0')})`,
  ];
}

/**
 * The command line: plan, and with --broadcast deploy, read back, record, and finish genesis and metadata; with
 * --check only read back and record. A pending record is written before sending and replaced after the checks.
 */
export async function main(argv) {
  const options = readOptions(argv);
  if (options.help) {
    const text = fs.readFileSync(import.meta.filename, 'utf8').split('\n').slice(1);
    return console.log(text.slice(0, text.findIndex((line) => !line.startsWith('//'))).map((line) => line.slice(3)).join('\n'));
  }
  const plan = await preflight(options);
  options.adminIsSingleKey = !plan.adminIsContract;
  console.log(options.check ? 'Expected' : 'Plan');
  printPlan(options, plan);
  if (plan.shortfall && !options.check) refuse(plan.shortfall);
  if (!options.check && !options.broadcast) return console.log('\nNothing was sent. Add --broadcast to deploy.');

  let replaces = false;
  let entry = { status: 'pending', admin: options.admin, ...plan.source, startedAt: new Date().toISOString() };
  if (options.check) {
    // The code comparison below ties the contract to this source; the commit it was sent from is unknown.
    const earlier = readRecords(options.records)[options.networkName]?.[options.kind];
    const known = earlier && (earlier.status === 'pending' || same(earlier.address, options.check));
    if (earlier && !known && !options.replace) refuse(`The record names ${earlier.address}. Use --replace to record this one instead`);
    replaces = !known;
    entry = { ...(known ? earlier : { admin: options.admin }), address: options.check };
  } else {
    await confirmMainnet(options);
    // Written first: if the connection drops after sending, a second run must not create a second token.
    record(options, entry, { replaces: true });
    try {
      entry = { ...entry, status: 'unchecked', ...(options.wallet ? await broadcastWithWallet(options, plan) : broadcast(options, plan)) };
    } catch (error) {
      throw new DeployError(`${error.message}\n\nThe transaction may still have gone through. Check the deployer on ` +
        'HashScan before trying again.');
    }
    record(options, entry);
    console.log(`\nDeployed ${entry.address}\n  transaction ${entry.txHash}`);
  }

  console.log('\nReading it back from the network');
  const { checks, details } = await inspect(options, plan, entry.address);
  await report({ checks });
  entry = { ...entry, status: 'checked', ...details, checkedAt: new Date().toISOString() };
  record(options, entry, { replaces });
  if (options.kind === 'controller' && !options.check) {
    const sent = await finishGenesis(options, entry.address, details);
    if (sent.genesisTransaction) {
      entry = { ...entry, ...sent };
      record(options, entry);
      console.log(`\nMinted ${BigInt(options.genesis).toLocaleString('en-US')} XFN to the administrator\n  transaction ${sent.genesisTransaction}`);
    }
    const metadata = await finishMetadata(options, details);
    if (metadata.metadataTransaction) {
      entry = { ...entry, ...metadata };
      record(options, entry);
      console.log(`\nSet the token's metadata field to ${METADATA_URL}\n  transaction ${metadata.metadataTransaction}`);
    }
  }
  if (options.verify) await verifySource(options, entry.address, entry.txHash);

  console.log(`\nDone. Commit ${path.relative(process.cwd(), options.records)}. Next:`);
  nextSteps(options, entry.address, details).forEach((step, i) => console.log(`  ${i + 1}. ${step}`));
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) {
  main(process.argv.slice(2)).catch((error) => {
    console.error(`\n${redact(error instanceof DeployError || error.code?.startsWith('ERR_PARSE_ARGS') ? error.message : error.stack)}`);
    process.exitCode = 1;
  });
}
