#!/usr/bin/env node
// Creates XFN on Algorand and deploys its contracts, then checks the result. See "Deploy" in ../README.md.
//
//   node deploy/deploy.mjs token testnet
//   node deploy/deploy.mjs bridge testnet --remote-chain 11155111 \
//     --validators-a 0x...,0x... --quorum-a 2 --validators-b 0x...,0x... --quorum-b 2
//
// The account that pays is the one in .env next to this script, which `node deploy/wallet.mjs` makes, or the 25 words
// in DEPLOYER_MNEMONIC if that is set. Without --admin, the account that pays is also the administrator.
//
// Shows the plan and sends nothing unless given --broadcast. With it, each step looks at the network first and is
// skipped if it is done, so a run that was interrupted is finished by running it again.
//
// It deploys exactly the programs in ../artifacts, which CI compiles again from the source and compares. The deployer
// only pays: neither contract gives it any power once they are set up. The administrator's key is never needed here.
import child from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline/promises';
import { parseArgs } from 'node:util';
import { AlgorandClient, algo, microAlgos } from '@algorandfoundation/algokit-utils';
import algosdk from 'algosdk';
import { getBytes } from 'ethers';
import { CHAIN_IDS } from '../../protocol/protocol.mjs';
import { BRIDGE, CONTROLLER, Xfn, group, partyOf } from '../src/xfn.mjs';
import { ASSET_URL, checkLive, checkLocal, render } from './metadata.mjs';
import { readWallet } from './wallet.mjs';

const REPOSITORY = path.resolve(import.meta.dirname, '../../..');
export const NETWORKS = {
  mainnet: { chainId: CHAIN_IDS.algorand.mainnet, algod: 'https://mainnet-api.4160.nodely.dev', genesis: 'mainnet-v1.0', genesisHash: 'wGHE2Pwdvd7S12BL5FaOP20EGYesN73ktiC1qzkkit8=' },
  testnet: { chainId: CHAIN_IDS.algorand.testnet, algod: 'https://testnet-api.4160.nodely.dev', genesis: 'testnet-v1.0', genesisHash: 'SGO1GKSzyE7IEPItTxCByw9x8FmnrCDexi9/cOUJOiI=' },
  // For ../integration, against a network in Docker.
  local: { chainId: CHAIN_IDS.algorand.testnet, algod: 'http://127.0.0.1:14001' },
};
const UNIT = 1_000_000n;
const MAX_SUPPLY = 2_000_000_000n; // whole XFN
/** What each application's account has to hold for itself: its asset, its settings and its waiting proposals. */
const DEPOSIT = { controller: algo(1), bridge: algo(1) };
/** What the deployer must hold to create the token or a bridge. About a third stays locked with what it creates. */
const NEEDED = algo(3);
const MAX_SIGNATURES = 24;
const NONE = `0x${'0'.repeat(64)}`;
/** The metadata for the controller on mainnet: written here once it exists, then published and committed. */
const PUBLISHED = path.join(import.meta.dirname, '../metadata/algorand.mainnet.json');

export class DeployError extends Error {}
const refuse = (message) => { throw new DeployError(message); };

// ---------------------------------------------------------------- input

/** The account that pays: the 25 words in DEPLOYER_MNEMONIC, or else the account of .env. */
function payer() {
  // An environment variable, because a command line ends up in the shell's history and in the list of processes.
  let words = process.env.DEPLOYER_MNEMONIC;
  try { words ||= readWallet()?.words; } catch (error) { refuse(error.message); }
  if (!words) return undefined;
  try {
    const account = algosdk.mnemonicToSecretKey(words);
    return { account, address: account.addr.toString() };
  } catch { return refuse('DEPLOYER_MNEMONIC is not a valid Algorand mnemonic'); }
}

export function readOptions(argv, wallet = payer) {
  const { values, positionals } = parseArgs({
    args: argv, allowPositionals: true, strict: true,
    options: {
      admin: { type: 'string' }, genesis: { type: 'string', default: '10000000' }, 'remote-chain': { type: 'string' },
      'validators-a': { type: 'string' }, 'validators-b': { type: 'string' }, 'quorum-a': { type: 'string' }, 'quorum-b': { type: 'string' },
      records: { type: 'string', default: path.join(import.meta.dirname, 'deployments.json') },
      broadcast: { type: 'boolean', default: false },
      help: { type: 'boolean', default: false },
    },
  });
  if (values.help) return { help: true };
  const [kind, networkName, ...rest] = positionals;
  if (!['token', 'bridge'].includes(kind) || !Object.hasOwn(NETWORKS, networkName ?? '') || rest.length) {
    refuse('Usage: deploy.mjs <token|bridge> <testnet|mainnet> [--admin <address>] [options]');
  }
  // The account that pays administers at first, unless another administrator is named.
  values.admin ??= wallet()?.address;
  if (!values.admin) refuse('Name the administrator with --admin, or make an account first: node deploy/wallet.mjs');
  if (!algosdk.isValidAddress(values.admin ?? '') || values.admin === algosdk.ALGORAND_ZERO_ADDRESS_STRING) refuse('--admin must be an Algorand address');
  const options = { ...values, kind, networkName, network: NETWORKS[networkName] };
  if (kind === 'token') {
    if (!/^\d+$/.test(values.genesis) || BigInt(values.genesis) > MAX_SUPPLY) refuse(`--genesis is in whole XFN, from 0 to ${MAX_SUPPLY}`);
    options.genesisUnits = BigInt(values.genesis) * UNIT;
    return options;
  }
  if (!/^[1-9]\d*$/.test(values['remote-chain'] ?? '') || BigInt(values['remote-chain']) >= 2n ** 64n
    || BigInt(values['remote-chain']) === options.network.chainId) refuse('--remote-chain must be the chain ID of the other side');
  const members = (name) => {
    const list = (values[`validators-${name}`] ?? '').split(',').filter(Boolean).map((v) => v.trim().toLowerCase());
    if (!list.length || list.length > 16 || list.some((v) => !/^0x[0-9a-f]{40}$/.test(v) || /^0x0+$/.test(v))) {
      refuse(`--validators-${name} needs 1 to 16 Ethereum addresses`);
    }
    const quorum = values[`quorum-${name}`];
    if (!/^[1-9]\d*$/.test(quorum ?? '') || Number(quorum) > list.length) refuse(`--quorum-${name} must be from 1 to ${list.length}`);
    return [list, Number(quorum)];
  };
  const [[groupA, quorumA], [groupB, quorumB]] = [members('a'), members('b')];
  if (new Set([...groupA, ...groupB]).size !== groupA.length + groupB.length) refuse('A validator is listed twice; the two groups must not overlap');
  if (quorumA + quorumB > MAX_SIGNATURES) refuse(`The two quorums together can be at most ${MAX_SIGNATURES}: more signatures do not fit in one call`);
  return { ...options, groupA, groupB, quorumA, quorumB };
}

// ---------------------------------------------------------------- records and source

const readRecords = (options) => (fs.existsSync(options.records) ? JSON.parse(fs.readFileSync(options.records, 'utf8')) : {});
const recorded = (options) => readRecords(options)[options.networkName] ?? {};
function record(options, key, entry) {
  const records = readRecords(options);
  (records[options.networkName] ??= { chainId: String(options.network.chainId) })[key] = entry;
  fs.writeFileSync(`${options.records}.tmp`, `${JSON.stringify(records, null, 2)}\n`);
  fs.renameSync(`${options.records}.tmp`, options.records);
}

function sourceCommit(options) {
  const git = (...args) => child.execFileSync('git', ['-C', REPOSITORY, ...args], { encoding: 'utf8' }).trim();
  const changed = git('status', '--porcelain', '--', 'token/algorand', 'token/protocol', ':!token/algorand/deploy/deployments.json', ':!token/algorand/metadata/algorand.mainnet.json');
  if (changed && options.networkName === 'mainnet') refuse('Commit the contracts first, so what is deployed can be traced to a commit');
  return `${git('rev-parse', 'HEAD')}${changed ? ' with changes' : ''}`;
}

async function confirm(options, question, word) {
  if (options.networkName !== 'mainnet') return;
  if (!process.stdin.isTTY) refuse('A mainnet deployment has to be confirmed in a terminal');
  const terminal = readline.createInterface({ input: process.stdin, output: process.stdout });
  const answer = await terminal.question(`\n${question} Type ${word} to continue: `);
  terminal.close();
  if (answer.trim() !== word) refuse('Not confirmed; stopped here');
}

function report(checks) {
  for (const [label, passed] of checks) console.log(`  ${passed ? 'ok  ' : 'FAIL'} ${label}`);
  if (checks.some(([, passed]) => !passed)) refuse('This is not what was intended. Do not use it.');
}

// ---------------------------------------------------------------- network

/** A client for the network that was asked for, and no other: a node is known by its name and by its first block. */
export async function reach(network) {
  const algorand = AlgorandClient.fromConfig({ algodConfig: { server: process.env.ALGOD_SERVER || network.algod, token: process.env.ALGOD_TOKEN ?? '' } });
  const { genesisId, genesisHashB64 } = await algorand.client.algod.versionsCheck().do();
  const genesisHash = Buffer.from(genesisHashB64).toString('base64');
  if (network.genesis && (genesisId !== network.genesis || genesisHash !== network.genesisHash)) {
    refuse(`The node is on ${genesisId} (${genesisHash}), not ${network.genesis}`);
  }
  return { algorand, genesisHash };
}

async function connect(options) {
  const { algorand, genesisHash } = await reach(options.network);
  options.genesisHash = genesisHash;
  const paying = payer();
  if (!paying) refuse('Make the account that pays with node deploy/wallet.mjs, or set DEPLOYER_MNEMONIC to its 25 words');
  delete process.env.DEPLOYER_MNEMONIC;
  algorand.setSigner(paying.account.addr, algosdk.makeBasicAccountTransactionSigner(paying.account));
  return { algorand, deployer: paying.address };
}

/** Stops before anything is sent if the deployer could not pay for all of it. */
async function requireFunds(algorand, deployer) {
  const { balance } = await algorand.account.getInformation(deployer);
  if (balance.microAlgo < NEEDED.microAlgo) refuse(`The deployer ${deployer} holds ${balance.algo} ALGO. Send it ${NEEDED.algo} ALGO first`);
}

const program = (spec) => {
  const { approval, clear } = JSON.parse(spec).byteCode;
  return { approvalProgram: Buffer.from(approval, 'base64'), clearStateProgram: Buffer.from(clear, 'base64') };
};

/** Sends the committed bytes, so no node's compiler is trusted. Returns the application's ID and its transaction. */
async function createApplication(algorand, sender, spec, args) {
  const { methods, state } = JSON.parse(spec);
  const { ints, bytes } = state.schema.global;
  const { approvalProgram, clearStateProgram } = program(spec);
  const { appId, txIds } = await algorand.send.appCreateMethodCall({
    sender, approvalProgram, clearStateProgram, schema: { globalInts: ints, globalByteSlices: bytes, localInts: 0, localByteSlices: 0 },
    extraProgramPages: Math.ceil((approvalProgram.length + clearStateProgram.length) / 2048) - 1,
    method: new algosdk.ABIMethod(methods.find((m) => m.name === 'create')), args, suppressLog: true,
  });
  return { appId, txId: txIds.at(-1) };
}
export const create = async (...args) => (await createApplication(...args)).appId;

/** The SHA-256 of a compiled approval program, as the records name it. */
export const programHash = (spec) => crypto.createHash('sha256').update(program(spec).approvalProgram).digest('hex');

/** The deployed program is the committed one, and nobody can replace it: neither contract has code for an update. */
export async function isOurs(algorand, id, spec) {
  const { params } = await algorand.client.algod.getApplicationByID(id).do();
  const { approvalProgram, clearStateProgram } = program(spec);
  return approvalProgram.equals(params.approvalProgram) && clearStateProgram.equals(params.clearStateProgram);
}

async function fund(algorand, sender, receiver, target) {
  const { balance } = await algorand.account.getInformation(receiver);
  if (balance.microAlgo < target.microAlgo) {
    await algorand.send.payment({ sender, receiver, amount: microAlgos(target.microAlgo - balance.microAlgo), suppressLog: true });
  }
}

const show = (title, rows) => {
  console.log(title);
  for (const [name, value] of rows) console.log(`  ${name.padEnd(16)} ${value}`);
};

/** What must be true of the token on the network, whoever asks. Needs no key. */
export async function tokenChecks(algorand, { controller, asset, admin }) {
  const xfn = new Xfn(algorand, { controller });
  const here = xfn.controller.appAddress.toString();
  const { params } = await algorand.client.algod.getAssetByID(BigInt(asset)).do();
  const state = await xfn.controller.state.global.getAll();
  const none = (address) => !address || address === algosdk.ALGORAND_ZERO_ADDRESS_STRING;
  const checks = [
    ['the controller runs the committed program', await isOurs(algorand, controller, CONTROLLER)],
    ['the controller names this asset as XFN', BigInt(state.xfn) === BigInt(asset)],
    ['XFN has 6 decimals and at most 2,000,000,000 units', params.decimals === 6 && params.total === MAX_SUPPLY * UNIT && params.unitName === 'XFN'],
    ['the controller created it', params.creator === here],
    ['nobody can freeze, take or change it', !params.defaultFrozen && [params.manager, params.freeze, params.clawback].every(none)],
    ['what is not minted is in its reserve address, the controller', params.reserve === here],
    ['it links to the metadata that names this controller and holds its hash', params.url === ASSET_URL && Buffer.from(params.metadataHash ?? []).toString('hex') === render(controller).hash],
    ['the administrator is the intended one', state.admin === admin],
  ];
  return { checks, state, here };
}

async function deployToken(options, { algorand, deployer }) {
  const known = recorded(options).token;
  show(`Token on ${options.networkName}`, [
    ['Chain ID', options.network.chainId], ['Pays', deployer],
    ['Administrator', options.admin === deployer ? `${options.admin} (the account that pays)` : options.admin],
    ['Genesis supply', `${options.genesis} XFN to ${options.admin}`], ['Controller', known ? `${known.controller} (already created)` : 'new'], ['Source', sourceCommit(options)],
  ]);
  if (!options.broadcast) return console.log('\nNothing was sent. Add --broadcast to deploy.');
  // The asset's link and hash are permanent, so what they point to has to be right before the asset exists.
  checkLocal();
  const published = async (application, advice = '') => {
    if (options.networkName !== 'mainnet' || known?.asset) return;
    const problems = await checkLive(application);
    if (problems.length) refuse(`The published metadata is not ready:\n  ${problems.join('\n  ')}${advice}`);
  };
  // The website and the logo first. The metadata itself names the controller, so it is checked once that exists.
  if (!known) await published();
  if (!known) await requireFunds(algorand, deployer);
  if (!known) await confirm(options, 'This creates XFN with a permanent genesis supply.', 'XFN');
  // Everything the read-only check in verify.mjs compares with the network, and what a later reader needs to find it.
  const entry = known ?? {};
  const keep = (more) => record(options, 'token', Object.assign(entry, more));
  if (!known) {
    const made = await createApplication(algorand, deployer, CONTROLLER, [options.admin, options.genesisUnits]);
    keep({
      controller: String(made.appId), admin: options.admin, genesis: options.genesis, genesisHash: options.genesisHash,
      controllerTransaction: made.txId, controllerProgram: programHash(CONTROLLER),
    });
  }
  const controller = BigInt(entry.controller);

  const xfn = new Xfn(algorand, { controller });
  await fund(algorand, deployer, xfn.controller.appAddress, DEPOSIT.controller);
  const metadata = render(controller);
  if (!await xfn.asset()) {
    const { return: hash } = await xfn.call(xfn.controller, 'metadata_hash', deployer);
    if (Buffer.from(hash).toString('hex') !== metadata.hash) refuse('The controller works out another metadata hash than deploy/metadata.mjs');
    if (options.networkName === 'mainnet') fs.writeFileSync(PUBLISHED, metadata.file);
    await published(controller, `\nPublish ${PUBLISHED} at ${ASSET_URL.replace(/#arc3$/, '')}, then run this again. Controller ${controller} is created.`);
    const { txIds } = await xfn.call(xfn.controller, 'create_token', deployer);
    keep({ assetTransaction: txIds.at(-1) });
  }
  const asset = await xfn.asset();
  keep({ asset: String(asset), metadataHash: metadata.hash, commit: sourceCommit(options) });

  console.log(`\nController ${controller}, asset ${asset}`);
  const { checks, state } = await tokenChecks(algorand, { controller, asset, admin: options.admin });
  report(checks);

  if (BigInt(state.pending_genesis) === 0n) return console.log('\nThe genesis supply is minted. The token is complete.');
  if (BigInt(state.pending_genesis) !== options.genesisUnits) refuse('The controller has another genesis supply than --genesis');
  // The administrator's key is here only if the administrator is the deployer.
  const holds = () => algorand.asset.getAccountInformation(options.admin, asset).catch(() => null);
  if (options.admin === deployer && !await holds()) await xfn.optIn(deployer);
  const optedIn = await holds();
  if (!optedIn) return console.log(`\nNext, the administrator opts in to asset ${asset}. Then run this again to mint the genesis supply.`);
  const { txIds } = await xfn.call(xfn.controller, 'mint_genesis', deployer);
  keep({ genesisTransaction: txIds.at(-1) });
  return console.log(`\nMinted ${options.genesis} XFN to the administrator. The token is complete.`);
}

/** What a new bridge has to know of the bridge it replaces: that bridge's party and the party it was paired with. */
async function predecessorOf(options, algorand, { token, previousBridge }) {
  if (!previousBridge) return null;
  if (previousBridge.remoteChain !== options['remote-chain']) refuse('The previous bridge leads to another chain, so the new one cannot replace it');
  const previous = new Xfn(algorand, { controller: token.controller, bridge: previousBridge.application });
  if (!await isOurs(algorand, BigInt(previousBridge.application), BRIDGE)) refuse('The previous bridge does not run the program in artifacts');
  const [route, state] = await Promise.all([previous.route(), previous.bridge.state.global.getAll()]);
  if (String(state.controller) !== token.controller) refuse('The previous bridge uses another controller');
  if (/^0x0+$/.test(route.counterpartBridge)) refuse('The previous bridge was never paired, so nothing can be on its way to it. Remove its entry');
  return { bridge: route.bridge, counterpart: route.counterpartBridge };
}

async function deployBridge(options, { algorand, deployer }) {
  const { token, bridge: known, previousBridge } = recorded(options);
  if (!token?.asset) refuse('Deploy the token first');
  if (known && known.remoteChain !== options['remote-chain']) refuse(`${options.records} already has a bridge to chain ${known.remoteChain}`);
  // To replace a bridge, its entry is renamed to "previousBridge". See "Replacing the bridge" in the README.
  const predecessor = known?.predecessor ?? await predecessorOf(options, algorand, { token, previousBridge });
  show(`Bridge on ${options.networkName}`, [
    ['Chain ID', options.network.chainId], ['Other chain', options['remote-chain']], ['Controller', token.controller],
    ['Administrator', options.admin === deployer ? `${options.admin} (the account that pays)` : options.admin],
    ['Group A', `${options.quorumA} of ${options.groupA.length}: ${options.groupA.join(', ')}`],
    ['Group B', `${options.quorumB} of ${options.groupB.length}: ${options.groupB.join(', ')}`],
    ['Replaces', predecessor ? `${predecessor.bridge}, and mints what was burned for it` : 'no bridge'],
    ['Pays', deployer], ['Bridge', known ? `${known.application} (already created)` : 'new'], ['Source', sourceCommit(options)],
  ]);
  if (!options.broadcast) return console.log('\nNothing was sent. Add --broadcast to deploy.');
  if (!known) await requireFunds(algorand, deployer);
  if (!known) await confirm(options, 'This deploys the bridge with these validators.', 'BRIDGE');
  const application = BigInt(known?.application
    ?? await create(algorand, deployer, BRIDGE, [
      options.admin, BigInt(token.controller), BigInt(options['remote-chain']), getBytes(predecessor?.bridge ?? NONE), getBytes(predecessor?.counterpart ?? NONE),
    ]));
  if (!known) record(options, 'bridge', { application: String(application), remoteChain: options['remote-chain'] });

  const xfn = new Xfn(algorand, { controller: token.controller, bridge: application });
  const wanted = { group_a: group(options.groupA), group_b: group(options.groupB), quorum_a: BigInt(options.quorumA), quorum_b: BigInt(options.quorumB) };
  await fund(algorand, deployer, xfn.bridge.appAddress, DEPOSIT.bridge);
  if ((await xfn.route()).epoch === 0n) await xfn.call(xfn.bridge, 'start', deployer, [wanted]);
  const [route, state, validators] = await Promise.all([xfn.route(), xfn.bridge.state.global.getAll(), xfn.bridge.state.box.getValue('validators')]);
  const party = partyOf(xfn.bridge.appAddress);
  record(options, 'bridge', {
    application: String(application), address: xfn.bridge.appAddress.toString(), party, tokenParty: route.token,
    remoteChain: options['remote-chain'], ...(predecessor && { predecessor }), commit: sourceCommit(options),
  });
  const bytes = (v) => Buffer.from(v).toString('hex');
  console.log(`\nBridge ${application}`);
  report([
    ['the bridge runs the committed program', await isOurs(algorand, application, BRIDGE)],
    ['it uses this controller and its XFN', String(state.controller) === token.controller && BigInt(state.xfn) === BigInt(token.asset)],
    ['it is on the right network and serves the other chain', route.localChainId === options.network.chainId && route.counterpartChainId === BigInt(options['remote-chain'])],
    ['the administrator is the intended one', state.admin === options.admin],
    ['it replaces the intended bridge, or none', route.predecessor === (predecessor?.bridge ?? null) && route.predecessorCounterpart === (predecessor?.counterpart ?? null)],
    ['the validators are the intended ones', route.epoch === 1n && bytes(validators.group_a) === bytes(wanted.group_a)
      && bytes(validators.group_b) === bytes(wanted.group_b) && validators.quorum_a === wanted.quorum_a && validators.quorum_b === wanted.quorum_b],
  ]);
  return console.log(`\nOn the other chain, register chain ${options.network.chainId} with type 2, then pair its bridge with:
  bridge  ${party}
  token   ${route.token}`);
}

export async function main(argv) {
  const options = readOptions(argv);
  if (options.help) return console.log('See the comment at the top of this file and "Deploy" in ../README.md.');
  const connection = await connect(options);
  return options.kind === 'token' ? deployToken(options, connection) : deployBridge(options, connection);
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) {
  main(process.argv.slice(2)).catch((error) => {
    console.error(error instanceof DeployError ? `Stopped: ${error.message}` : error);
    process.exitCode = 1;
  });
}
