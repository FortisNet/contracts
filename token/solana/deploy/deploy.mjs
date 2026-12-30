#!/usr/bin/env node
// Creates XFN on Solana and deploys its programs, then checks the result. See "Deploy" in ../README.md.
//
//   node deploy/deploy.mjs token devnet --admin ADDRESS --payer ~/.config/solana/id.json
//   node deploy/deploy.mjs bridge devnet --payer ~/.config/solana/id.json --remote-chain 11155111 \
//     --validators-a 0x...,0x... --quorum-a 2 --validators-b 0x...,0x... --quorum-b 2
//
// Shows the plan and sends nothing unless given --broadcast. With it, each step looks at the network first and is
// skipped if it is done, so a run that was interrupted is finished by running it again.
//
// Programs are deployed with --final: nobody, including the deployer, can ever change them. The payer keeps no power.
// It needs Node.js 22+, the Solana CLI 4.4.2 and the programs' key pairs in deploy/keys, whose addresses are in the
// source. SOLANA_RPC_URL replaces the public RPC server, which is slow for deployments.
import child from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline/promises';
import { parseArgs } from 'node:util';
import {
  createKeyPairFromBytes, createSolanaRpc, generateKeyPair, getAddressFromPublicKey, getBase64EncodedWireTransaction, getSignatureFromTransaction, isAddress,
  isOffCurveAddress,
} from '@solana/kit';
import { CHAIN_IDS } from '../../protocol/protocol.mjs';
import * as x from '../src/xfn.mjs';

const PROJECT = path.resolve(import.meta.dirname, '..');
const REPOSITORY = path.resolve(PROJECT, '../..');
export const NETWORKS = {
  mainnet: { chainId: CHAIN_IDS.solana.mainnet, rpc: 'https://api.mainnet-beta.solana.com', genesis: '5eykt4UsFv8P8NJdTREpY1vzqKqZKvdpKuc147dw2N9d' },
  devnet: { chainId: CHAIN_IDS.solana.testnet, rpc: 'https://api.devnet.solana.com', genesis: 'EtWTRABZaYq6iMfeYKouRu166VU2xqa1wcaWoxPkrZBG' },
  // For ../integration, against a validator on this machine.
  local: { chainId: CHAIN_IDS.solana.testnet, rpc: 'http://127.0.0.1:8899' },
};
const UNIT = 1_000_000n;
const MAX_SUPPLY = 2_000_000_000n; // whole XFN
const PRIORITY = 100_000n; // micro-lamports for each compute unit: well under a cent for what is sent here

export class DeployError extends Error {}
const refuse = (message) => { throw new DeployError(message); };

// ---------------------------------------------------------------- input

export function readOptions(argv) {
  const { values, positionals } = parseArgs({
    args: argv, allowPositionals: true, strict: true,
    options: {
      admin: { type: 'string' }, payer: { type: 'string' }, genesis: { type: 'string', default: '10000000' }, 'remote-chain': { type: 'string' },
      'metadata-uri': { type: 'string', default: '' }, 'validators-a': { type: 'string' }, 'validators-b': { type: 'string' },
      'quorum-a': { type: 'string' }, 'quorum-b': { type: 'string' }, records: { type: 'string', default: path.join(import.meta.dirname, 'deployments.json') },
      broadcast: { type: 'boolean', default: false }, 'allow-single-key-admin': { type: 'boolean', default: false }, help: { type: 'boolean', default: false },
    },
  });
  if (values.help) return { help: true };
  const [kind, networkName, ...rest] = positionals;
  if (!['token', 'bridge'].includes(kind) || !Object.hasOwn(NETWORKS, networkName ?? '') || rest.length) {
    refuse('Usage: deploy.mjs <token|bridge> <devnet|mainnet> --payer <key pair file> [options]');
  }
  if (!values.payer) refuse('--payer must be the key pair file of the account that pays');
  const options = { ...values, kind, networkName, network: NETWORKS[networkName] };
  if (kind === 'token') {
    if (!isAddress(values.admin ?? '') || values.admin === x.NONE) refuse('--admin must be a Solana address');
    if (!/^\d+$/.test(values.genesis) || BigInt(values.genesis) > MAX_SUPPLY) refuse(`--genesis is in whole XFN, from 0 to ${MAX_SUPPLY}`);
    if (values['metadata-uri'] && !/^(https|ipfs|ar):\/\/\S{1,190}$/.test(values['metadata-uri'])) refuse('--metadata-uri must be an https, ipfs or ar address');
    options.genesisUnits = BigInt(values.genesis) * UNIT;
    return options;
  }
  if (values.admin) refuse('The bridge takes over the administrator of the token; leave out --admin');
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
  return { ...options, validators: { groupA, groupB, quorumA, quorumB } };
}

// ---------------------------------------------------------------- records and source

const readRecords = (options) => (fs.existsSync(options.records) ? JSON.parse(fs.readFileSync(options.records, 'utf8')) : {});
const recorded = (options) => readRecords(options)[options.networkName] ?? {};
function record(options, name, entry) {
  const records = readRecords(options);
  (records[options.networkName] ??= { chainId: String(options.network.chainId) })[name] = entry;
  fs.writeFileSync(`${options.records}.tmp`, `${JSON.stringify(records, null, 2)}\n`);
  fs.renameSync(`${options.records}.tmp`, options.records);
}

/**
 * A bridge's address comes from the token, its creator and a number. The bridge that replaces another takes the next
 * number, or it would be the same account again. Takes the records of one network.
 */
export const bridgeNumber = ({ bridge, previousBridge }) => BigInt(bridge?.id ?? (previousBridge ? BigInt(previousBridge.id ?? 1) + 1n : 1));

function sourceCommit(options) {
  const git = (...args) => child.execFileSync('git', ['-C', REPOSITORY, ...args], { encoding: 'utf8' }).trim();
  const changed = git('status', '--porcelain', '--', 'token/solana', 'token/protocol', ':!token/solana/deploy/deployments.json');
  if (changed && options.networkName === 'mainnet') refuse('Commit the programs first, so what is deployed can be traced to a commit');
  return `${git('rev-parse', 'HEAD')}${changed ? ' with changes' : ''}`;
}

async function confirm(options, question, answer) {
  if (options.networkName !== 'mainnet') return;
  if (!process.stdin.isTTY) refuse('A mainnet deployment has to be confirmed in a terminal');
  const terminal = readline.createInterface({ input: process.stdin, output: process.stdout });
  const given = await terminal.question(`\n${question} Type ${answer} to continue: `);
  terminal.close();
  if (given.trim() !== answer) refuse('Not confirmed; stopped here');
}

function report(checks) {
  for (const [label, passed] of checks) console.log(`  ${passed ? 'ok  ' : 'FAIL'} ${label}`);
  if (checks.some(([, passed]) => !passed)) refuse('This is not what was intended. Do not use it.');
}
const show = (title, rows) => {
  console.log(title);
  for (const [name, value] of rows) console.log(`  ${name.padEnd(16)} ${value}`);
};

// ---------------------------------------------------------------- network

const rpcUrl = (options) => process.env.SOLANA_RPC_URL || options.network.rpc;
const keyPair = async (file) => {
  try { return await createKeyPairFromBytes(Uint8Array.from(JSON.parse(fs.readFileSync(file, 'utf8')))); } catch { return refuse(`${file} is not a Solana key pair file`); }
};

class Connection {
  constructor(options, payer) {
    Object.assign(this, { options, payer, rpc: createSolanaRpc(rpcUrl(options)) });
  }
  static async open(options) {
    const pair = await keyPair(options.payer);
    const c = new Connection(options, { pair, address: await getAddressFromPublicKey(pair.publicKey) });
    const genesis = await c.rpc.getGenesisHash().send();
    if (options.network.genesis && genesis !== options.network.genesis) refuse(`The RPC server is not on ${options.networkName}`);
    return c;
  }

  async account(a) {
    const { value } = await this.rpc.getAccountInfo(a, { encoding: 'base64', commitment: 'confirmed' }).send();
    return value && { owner: value.owner, executable: value.executable, data: Buffer.from(value.data[0], 'base64') };
  }

  /**
   * Sends one transaction and waits until it is final. A network that is busy can drop it, so it is sent until then.
   * `before` runs first, with the last block that can still take the transaction.
   */
  async send(instructions, signers = [], before = () => {}) {
    const { value: lifetime } = await this.rpc.getLatestBlockhash({ commitment: 'confirmed' }).send();
    const tx = await x.transaction({
      instructions: [x.priorityFee(PRIORITY), ...instructions], payer: this.payer.address, signers: [this.payer.pair, ...signers], lifetime,
    });
    const [wire, signature] = [getBase64EncodedWireTransaction(tx), getSignatureFromTransaction(tx)];
    before(lifetime.lastValidBlockHeight);
    await this.rpc.sendTransaction(wire, { encoding: 'base64', preflightCommitment: 'confirmed' }).send();
    for (;;) {
      const { value: [status] } = await this.rpc.getSignatureStatuses([signature]).send();
      if (status?.err) refuse(`Transaction ${signature} failed`);
      if (status?.confirmationStatus === 'finalized') return signature;
      if (!status && await this.rpc.getBlockHeight({ commitment: 'confirmed' }).send() > lifetime.lastValidBlockHeight) {
        refuse(`Transaction ${signature} was dropped. Run this again`);
      }
      await new Promise((resolve) => { setTimeout(resolve, 1000); });
      if (!status) await this.rpc.sendTransaction(wire, { encoding: 'base64', skipPreflight: true }).send();
    }
  }

  /** What is deployed at a program's address: its code, and who could change it. Null if nothing is. */
  async program(id) {
    const program = await this.account(id);
    if (!program) return null;
    const data = await this.account(x.addressOf(`0x${program.data.subarray(4, 36).toString('hex')}`));
    // 4 bytes state, 8 slot, 1 whether there is an authority, 32 authority, then the code.
    return { final: data.data[12] === 0, code: data.data.subarray(45) };
  }
}

const programFile = (name) => path.join(PROJECT, `target/deploy/xfn_${name}.so`);
const hashOf = (bytes) => crypto.createHash('sha256').update(bytes).digest('hex');
/** The network can add zeros after a program. */
const isCode = (deployed, file) => deployed.length >= file.length && deployed.subarray(0, file.length).equals(file) && deployed.subarray(file.length).every((b) => b === 0);

async function checkProgram(connection, name, id) {
  const file = fs.readFileSync(programFile(name));
  const deployed = await connection.program(id);
  return [
    [`the ${name} is the program built from this source (${hashOf(file).slice(0, 16)})`, deployed !== null && isCode(deployed.code, file)],
    [`nobody can change the ${name}`, deployed?.final === true],
  ];
}

async function deployProgram(connection, name, id) {
  if (await connection.program(id)) return;
  const { options } = connection;
  const keys = path.join(import.meta.dirname, `keys/${name}.json`);
  if (!fs.existsSync(keys)) refuse(`${keys} is missing: only its owner can deploy to ${id}`);
  console.log(`Deploying the ${name}...`);
  const result = child.spawnSync('solana', [
    'program', 'deploy', programFile(name), '--program-id', keys, '--final', '--url', rpcUrl(options), '--keypair', options.payer,
    '--with-compute-unit-price', String(PRIORITY), '--commitment', 'finalized', ...(options.networkName === 'local' ? ['--use-rpc'] : []),
  ], { encoding: 'utf8' });
  if (result.status !== 0) {
    // The server's address can contain a key.
    refuse(`Deployment failed. The Solana CLI says how to get the SOL of an unfinished one back.\n${`${result.stderr}${result.stdout}`.replaceAll(rpcUrl(options), '[rpc]')}`);
  }
}

function build() {
  const result = child.spawnSync(path.join(PROJECT, 'build.sh'), { encoding: 'utf8' });
  if (result.status !== 0) refuse(`The build failed\n${result.stderr ?? result.error}`);
}

/** A key pair's address is a point on the curve, an address of a multisig program is not. */
function checkAdmin(options) {
  const single = !isOffCurveAddress(options.admin);
  if (single && options.networkName === 'mainnet' && !options['allow-single-key-admin']) {
    refuse('One key alone controls the administrator. Use the vault of a multisig, such as Squads, or pass --allow-single-key-admin');
  }
  return single ? 'an account with a single key' : 'an account of a program, such as a multisig';
}

/** The recorded token. A run can stop before it knows whether its token was created; then the network has to say. */
async function knownToken(connection) {
  const { token } = recorded(connection.options);
  if (!token?.sentUntil || await connection.account(token.mint)) return token;
  if (await connection.rpc.getBlockHeight({ commitment: 'finalized' }).send() <= BigInt(token.sentUntil)) {
    refuse('The last run may still create its token. Wait two minutes, then run this again');
  }
  return undefined;
}

async function deployToken(connection) {
  const { options, payer } = connection;
  const known = await knownToken(connection);
  if (known && known.admin !== options.admin) refuse(`${options.records} has a token with another administrator, ${known.admin}`);
  const kind = checkAdmin(options);
  build();
  show(`Token on ${options.networkName}`, [
    ['Chain ID', options.network.chainId], ['Administrator', `${options.admin}, ${kind}`], ['Genesis supply', `${options.genesis} XFN to the administrator`],
    ['Payer', payer.address], ['Controller', `${x.CONTROLLER}${await connection.program(x.CONTROLLER) ? ' (already deployed)' : ''}`],
    ['Token', known ? `${known.mint} (already created)` : 'new'], ['Source', sourceCommit(options)],
  ]);
  if (!options.broadcast) return console.log('\nNothing was sent. Add --broadcast to deploy.');
  if (!known) await confirm(options, 'This deploys the controller for good and creates XFN with a permanent genesis supply.', 'XFN');
  await deployProgram(connection, 'controller', x.CONTROLLER);
  report(await checkProgram(connection, 'controller', x.CONTROLLER));

  let mint = known?.mint;
  if (!mint) {
    const pair = await generateKeyPair();
    mint = await getAddressFromPublicKey(pair.publicKey);
    const shared = { payer: payer.address, mint, mintAuthority: payer.address };
    const rent = await connection.rpc.getMinimumBalanceForRentExemption(82n).send();
    // All in one transaction, so the token never exists without the controller.
    await connection.send([
      x.computeLimit(300_000), ...x.createMint({ ...shared, rent }), await x.createMetadata({ ...shared, updateAuthority: options.admin, uri: options['metadata-uri'] }),
      await x.createTokenAccount({ ...shared, owner: options.admin }), await x.controller.initialize({ ...shared, admin: options.admin, genesisSupply: options.genesisUnits }),
    ], [pair], (block) => record(options, 'token', { mint, admin: options.admin, genesis: options.genesis, sentUntil: String(block) }));
  }
  if (!known || known.sentUntil) {
    record(options, 'token', {
      mint, controller: x.CONTROLLER, config: await x.configOf(mint), admin: options.admin, genesis: known?.genesis ?? options.genesis, commit: sourceCommit(options),
    });
  }

  const configAddress = await x.configOf(mint);
  const [token, config, metadata] = await Promise.all([connection.account(mint), connection.account(configAddress), connection.account(await x.metadataOf(mint))]);
  const state = x.readConfig(config.data);
  console.log(`\nToken ${mint}`);
  report([
    ['only the controller can mint it', token.owner === x.TOKEN_PROGRAM && token.data.readUInt32LE(0) === 1 && token.data.subarray(4, 36).toString('hex') === x.partyOf(configAddress).slice(2)],
    ['nobody can freeze or take it', token.data.readUInt32LE(46) === 0],
    ['it has 6 decimals and at most 2,000,000,000 units', token.data[44] === 6 && token.data.readBigUInt64LE(36) <= MAX_SUPPLY * UNIT],
    ['the administrator is the intended one', config.owner === x.CONTROLLER && state.mint === mint && state.admin === options.admin],
    ['wallets can show its name', metadata?.owner === x.METADATA_PROGRAM && metadata.data.includes('FortisNet Token')],
  ]);
  return console.log(`\nSupply ${token.data.readBigUInt64LE(36) / UNIT} XFN. The token is complete.`);
}

/** What a new bridge has to know of the bridge it replaces: that bridge's party and the party it was paired with. */
async function predecessorOf(connection, token, previousBridge) {
  if (!previousBridge) return undefined;
  const { options } = connection;
  if (previousBridge.remoteChain !== options['remote-chain']) refuse('The previous bridge leads to another chain, so the new one cannot replace it');
  const account = await connection.account(previousBridge.address);
  if (account?.owner !== x.BRIDGE) refuse(`The previous bridge ${previousBridge.address} is not on ${options.networkName}`);
  const state = x.readBridge(account.data);
  if (state.mint !== token.mint) refuse('The previous bridge is of another token');
  if (!state.counterpartType) refuse('The previous bridge was never paired, so nothing can be on its way to it. Remove its entry');
  return { bridge: x.partyOf(previousBridge.address), counterpart: state.counterpartBridge };
}

async function deployBridge(connection) {
  const { options, payer } = connection;
  const { token, bridge: known, previousBridge } = recorded(options);
  if (!token || token.sentUntil) refuse('Deploy the token first');
  if (known && known.remoteChain !== options['remote-chain']) refuse(`${options.records} already has a bridge to chain ${known.remoteChain}`);
  build();
  const bridge = await x.Bridge.at(token.mint, known?.creator ?? payer.address, bridgeNumber({ bridge: known, previousBridge }));
  const predecessor = await predecessorOf(connection, token, previousBridge);
  const { validators: v } = options;
  show(`Bridge on ${options.networkName}`, [
    ['Chain ID', options.network.chainId], ['Other chain', options['remote-chain']], ['Token', token.mint], ['Administrator', `${token.admin}, the token's`],
    ['Group A', `${v.quorumA} of ${v.groupA.length}: ${v.groupA.join(', ')}`], ['Group B', `${v.quorumB} of ${v.groupB.length}: ${v.groupB.join(', ')}`],
    ['Payer', payer.address], ['Program', `${x.BRIDGE}${await connection.program(x.BRIDGE) ? ' (already deployed)' : ''}`],
    ['Bridge', `${bridge.address}${known ? ' (already created)' : ''}`],
    ['Replaces', predecessor ? `${previousBridge.address}, and mints what was burned for it` : 'no bridge'], ['Source', sourceCommit(options)],
  ]);
  if (!options.broadcast) return console.log('\nNothing was sent. Add --broadcast to deploy.');
  if (!known) await confirm(options, 'This deploys the bridge for good, with these validators.', 'BRIDGE');
  await deployProgram(connection, 'bridge', x.BRIDGE);
  report(await checkProgram(connection, 'bridge', x.BRIDGE));
  const settings = { localChainId: options.network.chainId, counterpartChainId: options['remote-chain'], validators: v, predecessor };
  if (!await connection.account(bridge.address)) await connection.send([x.computeLimit(200_000), bridge.initialize(settings)]);
  record(options, 'bridge', {
    address: bridge.address, program: x.BRIDGE, creator: bridge.creator, id: String(bridge.id), party: bridge.party, tokenParty: x.partyOf(token.mint),
    remoteChain: options['remote-chain'], ...(predecessor && { predecessor }), commit: sourceCommit(options),
  });

  const account = await connection.account(bridge.address);
  const state = x.readBridge(account.data);
  console.log(`\nBridge ${bridge.address}`);
  report([
    ['it uses this token and its controller', account.owner === x.BRIDGE && state.mint === token.mint && state.config === await x.configOf(token.mint)],
    ['it is on the right network and serves the other chain', state.localChainId === options.network.chainId && state.counterpartChainId === BigInt(options['remote-chain'])],
    ['the administrator is the token\'s', state.admin === token.admin],
    ['it replaces the intended bridge, or none', state.predecessor === (predecessor?.bridge ?? x.NOBODY) && state.predecessorCounterpart === (predecessor?.counterpart ?? x.NOBODY)],
    ['the validators are the intended ones', JSON.stringify(state.validators) === JSON.stringify({ quorumA: v.quorumA, quorumB: v.quorumB, groupA: v.groupA, groupB: v.groupB })],
  ]);
  return console.log(`\nOn the other chain, register chain ${options.network.chainId} with type 2, then pair its bridge with:
  bridge  ${bridge.party}
  token   ${x.partyOf(token.mint)}`);
}

export async function main(argv) {
  const options = readOptions(argv);
  if (options.help) return console.log('See the comment at the top of this file and "Deploy" in ../README.md.');
  const connection = await Connection.open(options);
  return options.kind === 'token' ? deployToken(connection) : deployBridge(connection);
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) {
  main(process.argv.slice(2)).catch((error) => {
    console.error(error instanceof DeployError ? `Stopped: ${error.message}` : error);
    process.exitCode = 1;
  });
}
