#!/usr/bin/env node
// Issues XFN on Cardano, creates its bridge, and builds the administrator's transactions. See "Deploy" in ../README.md.
//
//   node deploy/deploy.mjs token testnet --admin addr_test1... --key-file deployer.sk [--broadcast]
//   node deploy/deploy.mjs bridge testnet --admin addr_test1... --key-file deployer.sk --remote-chain 11155111 \
//     --validators-a 02...,03...,02... --quorum-a 2 --validators-b 02...,03...,02... --quorum-b 2 [--broadcast]
//   node deploy/deploy.mjs change testnet controller '{"propose":{"kind":"minter","value":"<bridge>"}}' --from addr_test1...
//   node deploy/deploy.mjs publish testnet --key-file deployer.sk
//   node deploy/deploy.mjs registry mainnet [--logo registry/xfn.png]
//
// `token` and `bridge` show the plan and send nothing unless given --broadcast. With it, each step looks at the ledger
// first and is skipped if it is done, so a run that was interrupted is finished by running it again.
//
// The deployer pays: about 100 ada for the token and 100 for the bridge, most of which stays with the scripts. Each
// plan says how much is needed and how much the wallet holds, and nothing is sent from a wallet that holds too little.
//
// The deployer's wallet comes from .env next to this script, which `node deploy/wallet.mjs` makes with seed words
// that a wallet such as Eternl restores, or from --key-file: a file with a private key (ed25519_sk1... or
// ed25519e_sk1...), readable by you alone and outside the repository. Without --admin, the wallet of .env is also the
// administrator; hand that over to a multisig afterwards.
//
// `publish` looks whether the scripts are still published where the records say, and publishes again what is not.
// Anyone can do it; it costs the ada that stays with each script.
//
// `registry` prints what the Cardano Token Registry (CIP-26) needs for XFN, and the commands that make its entry.
// It sends nothing and needs no key.
//
// `change` prints an unsigned transaction for the administrator's wallet; --from is the address that pays for it. The
// changes are listed at `govern` in ../src/xfn.mjs. With --key-file and --broadcast it signs and sends instead.
// With --expired, a `cancel` clears away a proposal of the controller whose seven days are over, which anyone may do.
//
// Reads the network through Blockfrost, with BLOCKFROST_PROJECT_ID in the environment, or through your own node with
// OGMIOS_URL and KUPO_URL, or with --koios through the public Koios service, which needs no account.
import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline/promises';
import { parseArgs } from 'node:util';
import { Blockfrost, Koios, Kupmios, Lucid, getAddressDetails, validatorToScriptHash } from '@lucid-evolution/lucid';
import { SigningKey } from 'ethers';
import { CHAIN_IDS } from '../../protocol/protocol.mjs';
import * as xfn from '../src/xfn.mjs';
import { ENV_FILE, addressOf, walletIn } from './wallet.mjs';

export const NETWORKS = {
  mainnet: {
    chainId: CHAIN_IDS.cardano.mainnet, name: 'Mainnet', blockfrost: 'https://cardano-mainnet.blockfrost.io/api/v0', koios: 'https://api.koios.rest/api/v1',
    prefix: 'addr1',
  },
  testnet: {
    chainId: CHAIN_IDS.cardano.testnet, name: 'Preprod', blockfrost: 'https://cardano-preprod.blockfrost.io/api/v0', koios: 'https://preprod.koios.rest/api/v1',
    prefix: 'addr_test1',
  },
  // For ../integration.
  local: { chainId: CHAIN_IDS.cardano.testnet, name: 'Custom', prefix: 'addr_test1' },
};
const UNIT = 1_000_000n;
const MAX_SUPPLY = 2_000_000_000n; // whole XFN

export class DeployError extends Error {}
const refuse = (message) => { throw new DeployError(message); };
const json = (value) => JSON.stringify(value, (_, v) => (typeof v === 'bigint' ? String(v) : v));

// ---------------------------------------------------------------- input

const OPTIONS = {
  admin: { type: 'string' }, genesis: { type: 'string', default: '10000000' }, 'key-file': { type: 'string' }, 'remote-chain': { type: 'string' },
  'validators-a': { type: 'string' }, 'validators-b': { type: 'string' }, 'quorum-a': { type: 'string' }, 'quorum-b': { type: 'string' },
  from: { type: 'string' }, 'native-script': { type: 'string' }, signer: { type: 'string' }, logo: { type: 'string', default: 'registry/xfn.png' },
  seed: { type: 'string' }, nonce: { type: 'string', default: '' },
  records: { type: 'string', default: path.join(import.meta.dirname, 'deployments.json') },
  broadcast: { type: 'boolean', default: false }, help: { type: 'boolean', default: false }, expired: { type: 'boolean', default: false },
  koios: { type: 'boolean', default: false },
};

function readAddress(value, network, name) {
  let details;
  try { details = getAddressDetails(value ?? ''); } catch { /* reported below */ }
  if (!value?.startsWith(network.prefix) || !['Base', 'Enterprise'].includes(details?.type)) refuse(`${name} must be an address of this network (${network.prefix}...)`);
  return details.paymentCredential;
}

export function readValidators(values) {
  const list = (name) => (values[`validators-${name}`] ?? '').split(',').map((key) => key.trim().toLowerCase()).filter(Boolean)
    .map((key) => (key.startsWith('0x') ? key : `0x${key}`));
  const quorum = (name) => (/^\d+$/.test(values[`quorum-${name}`] ?? '') ? Number(values[`quorum-${name}`]) : 0);
  const validators = { groupA: list('a'), groupB: list('b'), quorumA: quorum('a'), quorumB: quorum('b') };
  const all = [...validators.groupA, ...validators.groupB];
  for (const key of all) {
    let compressed;
    try { compressed = SigningKey.computePublicKey(key, true); } catch { /* reported below */ }
    if (compressed !== key) refuse(`Not a compressed secp256k1 key: ${key}`);
  }
  if (new Set(all).size !== all.length) refuse('A validator can be listed only once, in one group');
  for (const name of ['A', 'B']) {
    const [size, needed] = [validators[`group${name}`].length, validators[`quorum${name}`]];
    if (size === 0 || size > 16) refuse(`--validators-${name.toLowerCase()} takes 1 to 16 keys`);
    if (needed < 1 || needed > size) refuse(`--quorum-${name.toLowerCase()} must be from 1 to ${size}`);
  }
  return validators;
}

export function readOptions(argv, env = process.env) {
  const { values, positionals } = parseArgs({ args: argv, allowPositionals: true, strict: true, options: OPTIONS });
  if (values.help) return { help: true };
  const [command, networkName, ...rest] = positionals;
  if (!['token', 'bridge', 'change', 'publish', 'registry'].includes(command) || !Object.hasOwn(NETWORKS, networkName ?? '')) {
    refuse('Usage: deploy.mjs <token|bridge|change|publish|registry> <testnet|mainnet> [options]; --help tells more');
  }
  const network = NETWORKS[networkName];
  // The wallet of .env, unless a key file is named. Its address is where it pays from and, by default, the administrator.
  const envWallet = values['key-file'] ? undefined : walletIn(env);
  let wallet;
  try { wallet = envWallet && addressOf(envWallet, network.name); } catch (error) { refuse(error.message); }
  const hasKey = Boolean(values['key-file'] || envWallet);
  const options = { ...values, command, networkName, network, envWallet };
  if (networkName !== 'local' && (process.env.XFN_TEST_BLUEPRINT || process.env.XFN_TEST_DELAY)) refuse('The test scripts are for the local network only');
  if (command === 'change') {
    const [target, change, ...more] = rest;
    if (!['controller', 'bridge'].includes(target) || !change || more.length) refuse('Usage: deploy.mjs change <network> <controller|bridge> <change as JSON>');
    if (!hasKey) readAddress(values.from, network, '--from');
    if (values.broadcast && !hasKey) refuse('--broadcast needs a key: --key-file, or the wallet that deploy/wallet.mjs makes');
    const signer = values.signer && readAddress(values.signer, network, '--signer');
    let parsed;
    try { parsed = JSON.parse(change); } catch { refuse('The change is not valid JSON'); }
    if (Object.keys(parsed).length !== 1) refuse('One change at a time');
    return { ...options, target, change: parsed, signer };
  }
  if (rest.length) refuse(`Unexpected: ${rest.join(' ')}`);
  if (command === 'registry') return options;
  if (!hasKey) refuse('A key is required to pay for the deployment: make a wallet with deploy/wallet.mjs, or name a --key-file');
  if (command === 'publish') return options;
  options.admin = values.admin ?? wallet;
  options.adminCredential = readAddress(options.admin, network, '--admin');
  if (command === 'token') {
    // Both come from deploy/vanity.mjs, which looks for a nonce that gives the policy an ID of a wanted form.
    if (values.seed !== undefined && !/^[0-9a-f]{64}#\d+$/.test(values.seed)) refuse('--seed is an output of the deployer: <transaction>#<index>');
    if (!/^([0-9a-f]{2}){0,32}$/.test(values.nonce)) refuse('--nonce is up to 32 bytes in hexadecimal');
    if (!/^\d+$/.test(values.genesis) || BigInt(values.genesis) > MAX_SUPPLY || BigInt(values.genesis) === 0n) refuse(`--genesis is in whole XFN, from 1 to ${MAX_SUPPLY}`);
    return { ...options, genesisUnits: BigInt(values.genesis) * UNIT };
  }
  if (!/^\d+$/.test(values['remote-chain'] ?? '') || BigInt(values['remote-chain']) === 0n) refuse('--remote-chain must be the chain ID on the other side');
  const remoteChain = BigInt(values['remote-chain']);
  if (remoteChain === network.chainId || remoteChain >= 2n ** 64n) refuse('--remote-chain must be another chain, below 2^64');
  return { ...options, remoteChain, validators: readValidators(values) };
}

function readKey(options) {
  const file = path.resolve(options['key-file']);
  const repository = path.resolve(import.meta.dirname, '../../..');
  if (file.startsWith(repository + path.sep)) refuse('Keep the key file outside the repository');
  if (!fs.existsSync(file)) refuse(`There is no ${file}`);
  if (fs.statSync(file).mode & 0o077) refuse('The key file must be readable by you alone (mode 600)');
  const key = fs.readFileSync(file, 'utf8').trim();
  if (!/^ed25519e?_sk1[a-z0-9]+$/.test(key)) refuse('The key file must hold a key like ed25519_sk1...');
  return key;
}

// ---------------------------------------------------------------- network

export async function connect({ networkName, network, slotConfig, koios }) {
  const { BLOCKFROST_PROJECT_ID: project, OGMIOS_URL: ogmios, KUPO_URL: kupo } = process.env;
  if (ogmios && kupo) return Lucid(new Kupmios(kupo, ogmios), network.name, slotConfig && { slotConfig });
  // A public service that needs no account. It sees the addresses asked about and the transactions sent through it.
  if (koios && network.koios) return Lucid(new Koios(network.koios), network.name);
  if (!project || !network.blockfrost) refuse('Set BLOCKFROST_PROJECT_ID, or OGMIOS_URL and KUPO_URL, or add --koios for the public Koios service');
  if (!project.startsWith(network.name.toLowerCase())) refuse(`This Blockfrost project is not for ${networkName}`);
  return Lucid(new Blockfrost(network.blockfrost, project), network.name);
}

/** Signs with the selected wallet and waits until the transaction is on the ledger. */
export async function send(lucid, building, ...otherKeys) {
  let signing = (await (await building).complete()).sign.withWallet();
  for (const key of otherKeys) signing = signing.sign.withPrivateKey(key);
  const signed = await signing.complete();
  const hash = await signed.submit();
  // A service may fail to describe a transaction that is on the ledger. Its change, back in the wallet, shows it too.
  const reached = await lucid.awaitTx(hash, 1_000).catch(() => isSpendable(lucid, hash));
  if (!reached) refuse(`${hash} did not reach the ledger. Run this again`);
  return hash;
}

/** Whether the wallet holds an output of a transaction, looked for over three minutes. */
async function isSpendable(lucid, hash) {
  for (let i = 0; i < 60; i++) {
    const own = await lucid.wallet().getUtxos().catch(() => []);
    if (own.some(({ txHash }) => txHash === hash)) return true;
    await new Promise((resolve) => { setTimeout(resolve, 3000); });
  }
  return false;
}

/** An output at an address, looked for there first: asking a service for the transaction that made it fails for some. */
async function outputAt(lucid, address, reference) {
  const is = ({ txHash, outputIndex }) => txHash === reference.txHash && outputIndex === reference.outputIndex;
  return (await lucid.utxosAt(address).catch(() => [])).find(is) ?? (await lucid.utxosByOutRef([reference]).catch(() => []))[0];
}

const readRecords = (options) => (fs.existsSync(options.records) ? JSON.parse(fs.readFileSync(options.records, 'utf8')) : {});
function record(options, changes) {
  const records = readRecords(options);
  records[options.networkName] = { chainId: String(options.network.chainId), ...records[options.networkName], ...changes };
  fs.writeFileSync(`${options.records}.tmp`, `${JSON.stringify(records, null, 2)}\n`);
  fs.renameSync(`${options.records}.tmp`, options.records);
}

const isScript = (utxo, script) => Boolean(utxo?.scriptRef) && validatorToScriptHash(utxo.scriptRef) === script.hash;

/** The scripts of a recorded deployment and the outputs they are published in, as ../src/xfn.mjs takes them. */
export async function load(lucid, entry) {
  if (!entry?.controller) refuse('No deployment is recorded for this network');
  const controller = xfn.controllerScript(lucid, entry.controller.seed, entry.controller.nonce);
  if (controller.hash !== entry.controller.hash) refuse('The recorded controller was made from other code than plutus.json');
  const deployment = { controller, refs: {} };
  const bridgeOf = (recorded) => {
    const bridge = xfn.bridgeScript(lucid, {
      seed: recorded.seed, controller: controller.hash, localChainId: entry.chainId, counterpartChainId: recorded.remoteChain,
      predecessor: recorded.predecessor,
    });
    if (bridge.hash !== recorded.hash) refuse('A recorded bridge was made from other code than plutus.json');
    return bridge;
  };
  // Transactions refer to the published scripts. One that is gone has to be published again before anything else.
  const published = async (recorded, script, name) => {
    if (!recorded?.reference) return undefined;
    const reference = await outputAt(lucid, controller.address, recorded.reference);
    if (!isScript(reference, script)) refuse(`The ${name} is no longer published where the records say. Run: deploy.mjs publish <network> --key-file ...`);
    return reference;
  };
  if (entry.bridge) deployment.bridge = bridgeOf(entry.bridge);
  deployment.refs.controller = await published(entry.controller, controller, 'controller');
  deployment.refs.bridge = await published(entry.bridge, deployment.bridge, 'bridge');
  // The bridge that was replaced, as a deployment of its own: pass it wherever the old bridge is meant.
  if (entry.previousBridge) {
    deployment.previous = {
      controller, bridge: bridgeOf(entry.previousBridge), refs: { controller: deployment.refs.controller },
    };
    deployment.previous.refs.bridge = await published(entry.previousBridge, deployment.previous.bridge, 'previous bridge');
  }
  return deployment;
}

async function confirm(options, question) {
  if (options.networkName !== 'mainnet') return;
  if (!process.stdin.isTTY) refuse('A mainnet deployment has to be confirmed in a terminal');
  const terminal = readline.createInterface({ input: process.stdin, output: process.stdout });
  const answer = await terminal.question(`\n${question} Type mainnet to continue: `);
  terminal.close();
  if (answer.trim() !== 'mainnet') refuse('Not confirmed; nothing was sent');
}

function report(checks) {
  for (const [label, passed] of checks) console.log(`  ${passed ? 'ok  ' : 'FAIL'} ${label}`);
  if (checks.some(([, passed]) => !passed)) refuse('This is not what was intended. Do not use it.');
}

// ---------------------------------------------------------------- deploy

/** Creates a script once and publishes it. `name` is 'controller' or 'bridge'. */
async function create(options, lucid, name, { scriptFor, build, extra }) {
  const step = (label, hash) => console.log(`  sent ${label}  ${hash}`);
  let entry = readRecords(options)[options.networkName]?.[name];
  if (!entry) {
    // An output that holds only ada and enough of it; spending it is what makes the script unique.
    const [wantedHash, wantedIndex] = (name === 'controller' && options.seed ? options.seed : '#').split('#');
    const seed = (await lucid.wallet().getUtxos()).find(({ txHash, outputIndex, assets }) => Object.keys(assets).length === 1 && assets.lovelace >= 20_000_000n
      && (!wantedHash || (txHash === wantedHash && outputIndex === Number(wantedIndex))));
    if (!seed) refuse(wantedHash ? '--seed has to be an output of the deployer with at least 20 ada and no tokens' : 'The deployer needs an output with at least 20 ada and no tokens');
    entry = { seed: { txHash: seed.txHash, outputIndex: seed.outputIndex }, hash: scriptFor(seed).hash, ...extra };
    // Written before anything is sent, so that an interrupted run finds the same script again.
    record(options, { [name]: entry });
  }
  const script = scriptFor(entry.seed);
  if (script.hash !== entry.hash) refuse(`The recorded ${name} was made from other code or other options`);
  const read = () => (name === 'controller' ? xfn.controllerState : xfn.bridgeState)(lucid, script).catch(() => null);
  if (!await read()) {
    // Looked for among the wallet's own outputs: asking a service for the transaction that made it fails for some.
    const seed = (await lucid.wallet().getUtxos()).find(({ txHash, outputIndex }) => txHash === entry.seed.txHash && outputIndex === entry.seed.outputIndex);
    if (!seed) refuse(`The output that ${name} was to be made from is already spent. Remove its entry from ${options.records} to start over`);
    step(`create ${name}`, await send(lucid, build(script, seed)));
  }
  const recorded = readRecords(options)[options.networkName].controller;
  const controller = name === 'controller' ? script : xfn.controllerScript(lucid, recorded.seed, recorded.nonce);
  entry = await publish(options, lucid, name, entry, controller, script, step);
  const reference = await outputAt(lucid, controller.address, entry.reference);
  return { script, ...await read(), isPublished: isScript(reference, script) };
}

/** Publishes a script unless it is published where its record says, and records where it is. */
async function publish(options, lucid, name, entry, controller, script, step) {
  const reference = entry.reference && await outputAt(lucid, controller.address, entry.reference);
  if (isScript(reference, script)) return entry;
  const hash = await send(lucid, xfn.publishScript(lucid, controller, script));
  step(`publish ${name}`, hash);
  const published = { ...entry, reference: { txHash: hash, outputIndex: 0 } };
  record(options, { [name]: published });
  return published;
}

/** Publishes again whatever script of the recorded deployment is no longer published. */
async function publishAgain(options, lucid) {
  const entry = readRecords(options)[options.networkName];
  if (!entry?.controller) refuse('No deployment is recorded for this network');
  const controller = xfn.controllerScript(lucid, entry.controller.seed, entry.controller.nonce);
  const bridgeOf = (recorded) => xfn.bridgeScript(lucid, {
    seed: recorded.seed, controller: controller.hash, localChainId: entry.chainId, counterpartChainId: recorded.remoteChain, predecessor: recorded.predecessor,
  });
  let sent = 0;
  for (const name of ['controller', 'bridge', 'previousBridge']) {
    if (!entry[name]) continue;
    const script = name === 'controller' ? controller : bridgeOf(entry[name]);
    if (script.hash !== entry[name].hash) refuse(`The recorded ${name} was made from other code than plutus.json`);
    await publish(options, lucid, name, entry[name], controller, script, (label, hash) => { sent++; console.log(`  sent ${label}  ${hash}`); });
  }
  return console.log(sent ? `Published ${sent}. Commit ${path.relative(process.cwd(), options.records)}.` : 'Every script is published where the records say.');
}

/** What the Cardano Token Registry needs for XFN, and how its entry is made. Sends nothing. */
export function registry(options) {
  const { controller } = readRecords(options)[options.networkName] ?? {};
  if (!controller?.checkedAt) refuse('Deploy the token first: its policy is part of what the registry is told');
  const entry = xfn.registryEntry(controller);
  const logo = path.resolve(import.meta.dirname, '..', options.logo);
  const size = fs.existsSync(logo) ? fs.statSync(logo).size : 0;
  const isPng = size > 8 && fs.readFileSync(logo).subarray(0, 8).equals(Buffer.from('89504e470d0a1a0a', 'hex'));
  report([
    ['the logo is a PNG image', isPng],
    ['the logo is at most 64 KB, which is all the registry takes', isPng && size <= 65_536],
  ]);
  // The tool reads each text as JSON, so the shell has to hand it the double quotes too.
  const quoted = (text) => `'${JSON.stringify(String(text)).replaceAll("'", `'\\''`)}'`;
  return console.log(`
Subject      ${entry.subject}
Fingerprint  ${entry.fingerprint}

The registry is for the main network. The policy is a Plutus script, so the entry names no policy and is signed with
a key of your own, kept for later changes. With token-metadata-creator (github.com/input-output-hk/offchain-metadata-tools):

  token-metadata-creator entry --init ${entry.subject}
  token-metadata-creator entry ${entry.subject} --name ${quoted(entry.name)} --description ${quoted(entry.description)}
  token-metadata-creator entry ${entry.subject} --ticker ${quoted(entry.ticker)} --url ${quoted(entry.url)} --logo '${logo}' --decimals ${entry.decimals}
  token-metadata-creator entry ${entry.subject} -a owner.skey
  token-metadata-creator entry ${entry.subject} --finalize

Then one pull request to github.com/cardano-foundation/cardano-token-registry that adds mappings/${entry.subject}.json in a single commit.`);
}

// ---------------------------------------------------------------- the deployer's ada

const inAda = (lovelace) => `${(Number(lovelace) / 1e6).toLocaleString('en-US', { maximumFractionDigits: 1 })} ada`;
const perByte = (lucid) => lucid.config().protocolParameters?.coinsPerUtxoByte ?? 4310n;
/** What the selected wallet holds in ada alone: outputs with tokens in them are not spent on a deployment. */
async function adaOf(lucid) {
  return (await lucid.wallet().getUtxos()).filter(({ assets }) => Object.keys(assets).length === 1).reduce((sum, { assets }) => sum + assets.lovelace, 0n);
}
/** The line of a plan that says who pays, what it holds and what is needed. `needed` is 0 for a run that only goes on. */
async function paidBy(lucid, needed) {
  const [address, held] = [await lucid.wallet().address(), await adaOf(lucid)];
  if (needed === 0n) return `${address}, which holds ${inAda(held)}`;
  return `${address}, which holds ${inAda(held)}; about ${inAda(needed)} are needed${held < needed ? ': NOT ENOUGH' : ''}`;
}
/** An output that holds only ada and enough of it to be the seed: the one that is asked for, or the first there is. */
const isSeed = ({ assets }) => Object.keys(assets).length === 1 && assets.lovelace >= 20_000_000n;
/** The line of a plan that names the output the policy will be made from, which deploy/vanity.mjs is given too. */
async function seedOf(lucid, options) {
  const seeds = (await lucid.wallet().getUtxos()).filter(isSeed).map(({ txHash, outputIndex }) => `${txHash}#${outputIndex}`);
  if (options.seed) return seeds.includes(options.seed) ? options.seed : `${options.seed}, which is NOT an output of this wallet with 20 ada and no tokens`;
  return seeds.length ? `${seeds[0]}${seeds.length > 1 ? `, the first of ${seeds.length} that would do` : ''}` : 'NONE: the wallet needs an output with at least 20 ada and no tokens';
}
/** Refuses before anything is sent or recorded if the wallet cannot pay for all of it. */
async function hasEnough(lucid, needed) {
  const held = await adaOf(lucid);
  if (held < needed) {
    refuse(`The deployer holds ${inAda(held)} and needs about ${inAda(needed)}. Send ${inAda(needed - held)} more to ${await lucid.wallet().address()}`);
  }
}

const same = (a, b) => json(a) === json(b);
const sorted = (values) => Object.entries(values ?? {}).sort(([a], [b]) => (a < b ? -1 : 1));
/** The script checks where the metadata is kept, not what it says, and it can never be corrected. */
export const isIntendedMetadata = ({ version, values, utxo }) => (
  version === 1n && same(sorted(values), sorted(xfn.METADATA)) && !utxo?.scriptRef);

async function deployToken(options, lucid) {
  const { controller } = readRecords(options)[options.networkName] ?? {};
  if (controller?.checkedAt) refuse(`XFN is already issued on ${options.networkName}: ${controller.hash}`);
  const { adminCredential: admin, genesisUnits: genesis } = options;
  // An interrupted run goes on with the nonce it began with.
  const nonce = controller?.nonce ?? options.nonce;
  if (controller && options.nonce && options.nonce !== controller.nonce) refuse('This deployment was begun with another nonce');
  plan([
    ['network', `${options.networkName} (chain ${options.network.chainId})`],
    ...(options.seed || nonce ? [['policy', `from ${options.seed ?? 'any output'} with nonce ${nonce || 'none'}`]] : []),
    ['administrator', `${options.admin} (${admin.type === 'Key' ? 'controlled by one key' : 'script'})`],
    ['genesis supply', `${BigInt(options.genesis).toLocaleString('en-US')} XFN, permanent, to the administrator`],
    ...Object.entries(xfn.METADATA).map(([name, value], i) => [i ? '' : 'metadata', `${name}: ${value}${i ? '' : '   (all of it permanent)'}`]),
    ['paid by', await paidBy(lucid, controller ? 0n : xfn.adaToDeploy('controller', perByte(lucid)))],
    ...(controller ? [] : [['seed', await seedOf(lucid, options)]]),
  ]);
  if (!options.broadcast) return console.log('\nNothing was sent. Add --broadcast to deploy.');
  if (!controller) await hasEnough(lucid, xfn.adaToDeploy('controller', perByte(lucid)));
  await confirm(options, 'This issues XFN on the public network.');
  console.log('');
  const { script, state, utxo, isPublished } = await create(options, lucid, 'controller', {
    scriptFor: (seed) => xfn.controllerScript(lucid, seed, nonce),
    build: (_, seed) => xfn.createToken(lucid, { seed, admin, genesis, recipient: options.admin, nonce }),
    extra: nonce ? { nonce } : {},
  });
  console.log('\nReading it back from the ledger');
  report([
    ['the supply is the genesis supply', state.supply === genesis],
    ['the genesis supply went to the administrator', await wentTo(lucid, utxo, options.admin, script.hash + xfn.NAMES.xfn, genesis)],
    ['the administrator controls it, and also holds the pause role', same(state.admin, admin) && same(state.pauser, admin)],
    ['nothing can mint yet, and nothing is announced', state.minter === null && state.pending.length === 0],
    ['no bridge fee, not paused', state.bridgeFeeBps === 0n && !state.paused],
    ['the metadata is in the CIP-68 form and says what was intended', isIntendedMetadata(await xfn.tokenMetadata(lucid, script).catch(() => ({})))],
    ['the script is published', isPublished],
  ]);
  record(options, { controller: { ...readRecords(options)[options.networkName].controller, admin: options.admin, genesisSupply: String(genesis), checkedAt: new Date().toISOString() } });
  return console.log(`\nXFN is ${script.hash}.${xfn.NAMES.xfn}\n       ${xfn.fingerprint(script.hash, xfn.NAMES.xfn)}
Commit ${path.relative(process.cwd(), options.records)}. Next, create the bridge.`);
}

/** What a new bridge has to know of the bridge it replaces: that bridge's party and the party it was paired with. */
async function predecessorOf(lucid, { chainId, controller, previousBridge }, remoteChain) {
  if (!previousBridge) return null;
  if (BigInt(previousBridge.remoteChain) !== remoteChain) refuse('The previous bridge leads to another chain, so the new one cannot replace it');
  const previous = xfn.bridgeScript(lucid, {
    seed: previousBridge.seed, controller: controller.hash, localChainId: chainId, counterpartChainId: previousBridge.remoteChain,
    predecessor: previousBridge.predecessor,
  });
  if (previous.hash !== previousBridge.hash) refuse('The previous bridge was made from other code than plutus.json');
  const { state } = await xfn.bridgeState(lucid, previous);
  if (!state.counterpart) refuse('The previous bridge was never paired, so nothing can be on its way to it. Remove its entry');
  return { bridge: xfn.partyOf(previous.address), counterpart: state.counterpart.bridge };
}

/**
 * Whether the transaction that made the state paid `amount` of `unit` to `address`. The script does not say who gets
 * the genesis supply. Once it has moved on there is nothing left to look at, and that is not held against it.
 */
async function wentTo(lucid, state, address, unit, amount) {
  const paid = (await lucid.utxosAt(address)).find(({ txHash, outputIndex }) => txHash === state.txHash && outputIndex === 2);
  if (paid) return paid.assets[unit] === amount;
  // Not at the administrator's address: it went elsewhere, unless it was there and has moved on since.
  const [elsewhere] = await lucid.utxosByOutRef([{ txHash: state.txHash, outputIndex: 2 }]).catch(() => []);
  return !elsewhere;
}

async function deployBridge(options, lucid) {
  const { chainId, controller, bridge, previousBridge } = readRecords(options)[options.networkName] ?? {};
  if (!controller?.checkedAt) refuse('Deploy the token first');
  if (bridge?.checkedAt) {
    refuse(`The bridge exists already: ${bridge.hash}. To replace it, rename its entry in ${options.records} to "previousBridge". See "Replacing the bridge" in the README`);
  }
  const { adminCredential: admin, validators, remoteChain } = options;
  const predecessor = bridge?.predecessor ?? await predecessorOf(lucid, { chainId, controller, previousBridge }, remoteChain);
  plan([
    ['network', `${options.networkName} (chain ${chainId})`],
    ['paired chain', String(remoteChain)],
    ['replaces', predecessor ? `${previousBridge.hash}, and mints what was burned for it` : 'no bridge'],
    ['administrator', options.admin],
    ['validators A', `${validators.quorumA} of ${validators.groupA.join(', ')}`],
    ['validators B', `${validators.quorumB} of ${validators.groupB.join(', ')}`],
    ['paid by', await paidBy(lucid, bridge ? 0n : xfn.adaToDeploy('bridge', perByte(lucid)))],
  ]);
  if (!options.broadcast) return console.log('\nNothing was sent. Add --broadcast to deploy.');
  if (!bridge) await hasEnough(lucid, xfn.adaToDeploy('bridge', perByte(lucid)));
  await confirm(options, 'This creates the bridge on the public network.');
  console.log('');
  const { script, state, isPublished } = await create(options, lucid, 'bridge', {
    scriptFor: (seed) => xfn.bridgeScript(lucid, { seed, controller: controller.hash, localChainId: chainId, counterpartChainId: remoteChain, predecessor }),
    build: (made, seed) => xfn.createBridge(lucid, { bridge: made, seed, admin, validators }),
    extra: { remoteChain: String(remoteChain), ...(predecessor && { predecessor }) },
  });
  console.log('\nReading it back from the ledger');
  const expected = { ...validators, quorumA: BigInt(validators.quorumA), quorumB: BigInt(validators.quorumB) };
  report([
    ['the administrator controls it, and is also the guardian', same(state.admin, admin) && same(state.guardian, admin)],
    ['the validators are the intended ones', same(state.validators, { groupA: expected.groupA, groupB: expected.groupB, quorumA: expected.quorumA, quorumB: expected.quorumB })],
    ['it is not paired yet, it is open, and nothing is announced', state.counterpart === null && !state.closed && state.pending.length === 0],
    ['the script is published', isPublished],
  ]);
  record(options, { bridge: { ...readRecords(options)[options.networkName].bridge, admin: options.admin, validators, checkedAt: new Date().toISOString() } });
  return console.log(`
Commit ${path.relative(process.cwd(), options.records)}. For the other chain:
  bridge  ${xfn.partyOf(script.address)}
  token   ${xfn.tokenParty(controller.hash)}
Next, the administrator:
  1. here: change ... controller '{"propose":{"kind":"minter","value":"${script.hash}"}}'
     and:  change ... bridge '{"propose":{"kind":"counterpart","value":{"bridge":"0x...","token":"0x...","chainType":1}}}'
  2. on the other chain's token: propose chain ${chainId} with type 2 (RAW32), and its bridge as minter
  3. two days later: activate all of them ('{"activate":"minter"}', '{"activate":"counterpart"}'), and setCounterpart there`);
}

const plan = (lines) => {
  console.log('Plan');
  for (const [name, value] of lines) console.log(`  ${name.padEnd(15)} ${value}`);
};

async function changeSettings(options, lucid) {
  const deployment = await load(lucid, readRecords(options)[options.networkName]);
  const nativeScript = options['native-script'] && { type: 'Native', script: fs.readFileSync(options['native-script'], 'utf8').trim() };
  const building = xfn.govern(lucid, deployment, options.target, options.change, { signer: options.signer || undefined, nativeScript, expired: options.expired });
  if (options.broadcast) {
    await confirm(options, `This changes the ${options.target}: ${json(options.change)}.`);
    return console.log(`sent ${await send(lucid, building)}`);
  }
  const complete = await (await building).complete();
  return console.log(`Unsigned transaction ${complete.toHash()}. It has to reach the ledger within 15 minutes.\n${complete.toCBOR()}`);
}

export async function main(argv, settings = {}) {
  const options = { ...readOptions(argv), ...settings };
  if (options.help) {
    const text = fs.readFileSync(import.meta.filename, 'utf8').split('\n').slice(1);
    return console.log(text.slice(0, text.findIndex((line) => !line.startsWith('//'))).map((line) => line.slice(3)).join('\n'));
  }
  if (options.command === 'registry') return registry(options);
  const key = options['key-file'] ? readKey(options) : options.envWallet?.key;
  const lucid = await connect(options);
  // Seed words give the address a wallet shows for them, a key alone its own address.
  if (options.envWallet?.seed) lucid.selectWallet.fromSeed(options.envWallet.seed, { addressType: 'Base', accountIndex: 0 });
  else if (key) lucid.selectWallet.fromPrivateKey(key);
  else lucid.selectWallet.fromAddress(options.from, await lucid.utxosAt(options.from));
  return { token: deployToken, bridge: deployBridge, change: changeSettings, publish: publishAgain }[options.command](options, lucid);
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) {
  // The wallet that deploy/wallet.mjs made. What the environment already says is not changed by it.
  if (fs.existsSync(ENV_FILE)) process.loadEnvFile(ENV_FILE);
  main(process.argv.slice(2)).catch((error) => {
    console.error(`\n${error instanceof DeployError ? error.message : error.stack}`);
    process.exitCode = 1;
  });
}
