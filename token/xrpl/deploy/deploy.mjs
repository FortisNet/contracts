#!/usr/bin/env node
// Issues XFN on the XRP Ledger and hands the issuing account to the validators. See "Deploy" in ../README.md.
//
//   node deploy/deploy.mjs testnet --admin r... --validators-a r...,r...,r... --quorum-a 2 \
//     --validators-b r...,r...,r... --quorum-b 2 --key-file ~/xfn-issuer.secret [--broadcast]
//
// Shows the plan and sends nothing unless given --broadcast. With it, each step looks at the ledger first and is
// skipped if it is done, so a run that stopped is finished by running it again. It stops twice for you: to fund the
// new issuing account, and to let the administrator opt in to XFN.
//
// The issuing account's key exists only during the deployment. The script creates it in --key-file, readable by you
// alone, and deletes it after the last step has made it useless: from then on only the validators together can act
// for the issuer. Until then, whoever has that file can issue XFN.
import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline/promises';
import { parseArgs } from 'node:util';
import { Client, Wallet, convertStringToHex, isValidClassicAddress } from 'xrpl';
import { CHAIN_IDS } from '../../protocol/protocol.mjs';
import { disableMasterKey, issuanceCreate, signerList, xfn } from '../src/xfn.mjs';

export const NETWORKS = {
  mainnet: { chainId: CHAIN_IDS.xrpl.mainnet, url: 'wss://xrplcluster.com', networkId: 0 },
  testnet: { chainId: CHAIN_IDS.xrpl.testnet, url: 'wss://s.altnet.rippletest.net:51233', networkId: 1 },
  // For ../integration. A standalone server closes a ledger only when it is told to.
  local: { chainId: CHAIN_IDS.xrpl.testnet, url: 'ws://127.0.0.1:6006', standalone: true },
};
const UNIT = 1_000_000n;
const MAX_SUPPLY = 2_000_000_000n; // whole XFN
const DOMAIN = 'fortisnet.io';
/** Reserves for the issuance, the signer list and 50 tickets, and fees for a long time. */
const FUNDING_XRP = 20;

export class DeployError extends Error {}
const refuse = (message) => { throw new DeployError(message); };

export function readOptions(argv) {
  const { values, positionals } = parseArgs({
    args: argv, allowPositionals: true, strict: true,
    options: {
      admin: { type: 'string' }, genesis: { type: 'string', default: '10000000' }, 'key-file': { type: 'string' },
      'validators-a': { type: 'string' }, 'validators-b': { type: 'string' },
      'quorum-a': { type: 'string' }, 'quorum-b': { type: 'string' },
      records: { type: 'string', default: path.join(import.meta.dirname, 'deployments.json') },
      broadcast: { type: 'boolean', default: false }, help: { type: 'boolean', default: false },
    },
  });
  if (values.help) return { help: true };
  const [networkName, ...rest] = positionals;
  if (!Object.hasOwn(NETWORKS, networkName ?? '') || rest.length) refuse('Usage: deploy.mjs <testnet|mainnet> --admin <address> [options]');
  if (!isValidClassicAddress(values.admin ?? '')) refuse('--admin must be an XRP Ledger address (r...)');
  if (!/^\d+$/.test(values.genesis) || BigInt(values.genesis) > MAX_SUPPLY) refuse(`--genesis is in whole XFN, from 0 to ${MAX_SUPPLY}`);
  if (!values['key-file']) refuse('--key-file is required: where to keep the issuer key until the deployment is finished');
  const list = (name) => (values[`validators-${name}`] ?? '').split(',').map((v) => v.trim()).filter(Boolean);
  const validators = {
    groupA: list('a'), quorumA: Number(values['quorum-a']), groupB: list('b'), quorumB: Number(values['quorum-b']),
  };
  // Checks them. The issuer is not known yet, so any other account stands in for it.
  signerList(Wallet.generate().classicAddress, validators);
  return { ...values, networkName, network: NETWORKS[networkName], validators, genesisUnits: BigInt(values.genesis) * UNIT };
}

function issuerWallet(options) {
  const file = path.resolve(options['key-file']);
  const repository = path.resolve(import.meta.dirname, '../../..');
  if (file.startsWith(repository + path.sep)) refuse('Keep the key file outside the repository');
  if (!fs.existsSync(file)) {
    fs.writeFileSync(file, `${Wallet.generate().seed}\n`, { mode: 0o600, flag: 'wx' });
  }
  if (fs.statSync(file).mode & 0o077) refuse('The key file must be readable by you alone (mode 600)');
  return Wallet.fromSeed(fs.readFileSync(file, 'utf8').trim());
}

const readRecords = (options) => (fs.existsSync(options.records) ? JSON.parse(fs.readFileSync(options.records, 'utf8')) : {});
function record(options, entry) {
  const records = { ...readRecords(options), [options.networkName]: { chainId: String(options.network.chainId), ...entry } };
  fs.writeFileSync(`${options.records}.tmp`, `${JSON.stringify(records, null, 2)}\n`);
  fs.renameSync(`${options.records}.tmp`, options.records);
}

/** Reads from the last validated ledger; null when there is no such thing there. */
async function ask(client, request) {
  try { return (await client.request({ ledger_index: 'validated', ...request })).result; } catch (error) {
    if (['actNotFound', 'entryNotFound', 'objectNotFound'].includes(error.data?.error)) return null;
    throw error;
  }
}

/** Sends a transaction and waits until it is final. */
export async function submit(client, network, transaction, wallet) {
  if (!network.standalone) {
    const { result } = await client.submitAndWait(transaction, { wallet });
    if (result.meta.TransactionResult !== 'tesSUCCESS') refuse(`${transaction.TransactionType}: ${result.meta.TransactionResult}`);
    return result;
  }
  const { tx_blob: blob, hash } = wallet.sign(await client.autofill(transaction));
  return submitBlob(client, blob, hash);
}
export async function submitBlob(client, blob, hash) {
  const { result } = await client.request({ command: 'submit', tx_blob: blob });
  await client.request({ command: 'ledger_accept' });
  const final = (await client.request({ command: 'tx', transaction: hash })).result;
  if (final.meta?.TransactionResult !== 'tesSUCCESS') refuse(`${final.tx_json?.TransactionType}: ${final.meta?.TransactionResult ?? result.engine_result}`);
  return final;
}

async function confirm(options, question, word) {
  if (options.networkName !== 'mainnet') return;
  if (!process.stdin.isTTY) refuse('A mainnet deployment has to be confirmed in a terminal');
  const terminal = readline.createInterface({ input: process.stdin, output: process.stdout });
  const answer = await terminal.question(`\n${question} Type ${word} to continue: `);
  terminal.close();
  if (answer.trim() !== word) refuse('Not confirmed; stopped here');
}

/** What is on the ledger, compared with what was intended. Returns [label, passed] pairs. */
export async function inspect(client, { issuer, issuanceId, admin, validators, genesisUnits }) {
  const account = await ask(client, { command: 'account_info', account: issuer, signer_lists: true });
  const { node } = await ask(client, { command: 'ledger_entry', mpt_issuance: issuanceId });
  const holding = await ask(client, { command: 'ledger_entry', mptoken: { mpt_issuance_id: issuanceId, account: admin } });
  const wanted = issuanceCreate(issuer);
  const signers = signerList(issuer, validators);
  const [list] = account.signer_lists ?? account.account_data.signer_lists ?? [];
  const entries = (l) => JSON.stringify(l?.SignerEntries.map(({ SignerEntry: e }) => [e.Account, e.SignerWeight]).sort());
  return [
    ['XFN has 6 decimals and a cap of 2,000,000,000', node.AssetScale === 6 && node.MaximumAmount === wanted.MaximumAmount],
    // Locking, clawback and approval of holders are each a flag; so an exact match rules them out.
    ['it cannot be frozen, taken back or restricted', node.Flags === wanted.Flags && node.MutableFlags === undefined],
    ['the network takes no transfer fee', (node.TransferFee ?? 0) === 0],
    ['its description is the intended one', node.MPTokenMetadata === wanted.MPTokenMetadata],
    ['the genesis supply went to the administrator', BigInt(node.OutstandingAmount ?? 0) === genesisUnits
      && BigInt(holding?.node.MPTAmount ?? 0) === genesisUnits],
    ['the signers are the validators, and both groups are needed',
      list?.SignerQuorum === signers.SignerQuorum && entries(list) === entries(signers)],
    ['the issuer\'s own key is disabled, and it has no other', account.account_flags.disableMasterKey && !account.account_data.RegularKey],
  ];
}

async function deploy(options, client) {
  const { network, admin, validators, genesisUnits } = options;
  const earlier = readRecords(options)[options.networkName];
  if (earlier?.checkedAt) refuse(`XFN is already issued on ${options.networkName} by ${earlier.issuer}`);
  if (network.networkId !== undefined) {
    const { info } = (await client.request({ command: 'server_info' })).result;
    if ((info.network_id ?? 0) !== network.networkId) refuse(`The server is on network ${info.network_id}, not ${options.networkName}`);
  }
  const adminAccount = await ask(client, { command: 'account_info', account: admin, signer_lists: true });
  if (!adminAccount) refuse('The administrator account does not exist on this ledger');
  const single = !adminAccount.account_flags.disableMasterKey;

  console.log('Plan');
  const { SignerQuorum: quorum } = signerList(Wallet.generate().classicAddress, validators);
  for (const [name, value] of [
    ['network', `${options.networkName} (chain ${network.chainId})`],
    ['administrator', `${admin} (${single ? 'controlled by one key' : 'multisig'})`],
    ['genesis supply', `${BigInt(options.genesis).toLocaleString('en-US')} XFN, permanent`],
    ['validators A', `${validators.quorumA} of ${validators.groupA.join(', ')}`],
    ['validators B', `${validators.quorumB} of ${validators.groupB.join(', ')}`],
    ['signatures', `${quorum} of ${validators.groupA.length + validators.groupB.length}, so that both quorums are always met`],
    ['last step', 'disable the issuer\'s key for good'],
  ]) console.log(`  ${name.padEnd(15)} ${value}`);
  if (!options.broadcast) return console.log('\nNothing was sent. Add --broadcast to deploy.');

  await confirm(options, 'This issues XFN on the public network.', 'mainnet');
  const wallet = issuerWallet(options);
  const issuer = wallet.classicAddress;
  const account = await ask(client, { command: 'account_info', account: issuer, signer_lists: true });
  if (!account) return console.log(`\nSend ${FUNDING_XRP} XRP to the new issuing account ${issuer}, then run this again.`);
  const send = async (transaction) => {
    const result = await submit(client, network, transaction, wallet);
    console.log(`  sent ${transaction.TransactionType}  ${result.hash}`);
    return result;
  };
  console.log('');
  if (account.account_data.Domain !== convertStringToHex(DOMAIN)) await send({ TransactionType: 'AccountSet', Account: issuer, Domain: convertStringToHex(DOMAIN) });

  const { account_objects: issued } = await ask(client, { command: 'account_objects', account: issuer, type: 'mpt_issuance' });
  if (issued.length > 1) refuse('This account has issued more than one token. Use a new key file');
  const issuanceId = issued[0]?.mpt_issuance_id ?? (await send(issuanceCreate(issuer))).meta.mpt_issuance_id;
  const { node } = await ask(client, { command: 'ledger_entry', mpt_issuance: issuanceId });

  if (genesisUnits > 0n && BigInt(node.OutstandingAmount ?? 0) === 0n) {
    if (!await ask(client, { command: 'ledger_entry', mptoken: { mpt_issuance_id: issuanceId, account: admin } })) {
      return console.log(`\nThe administrator has to opt in to XFN: from ${admin}, send\n  ${JSON.stringify({
        TransactionType: 'MPTokenAuthorize', Account: admin, MPTokenIssuanceID: issuanceId,
      })}\nthen run this again.`);
    }
    await send({ TransactionType: 'Payment', Account: issuer, Destination: admin, Amount: xfn(issuanceId, genesisUnits) });
  }
  const target = { issuer, issuanceId, admin, validators, genesisUnits };
  await send(signerList(issuer, validators));
  // Everything but the key has to be right before the key is given up, because nothing could be repaired after.
  const before = (await inspect(client, target)).slice(0, -1);
  report(before);
  await confirm(options, 'Next, the issuer\'s key is disabled. This cannot be undone.', 'disable');
  await send(disableMasterKey(issuer));

  console.log('\nReading it back from the ledger');
  report(await inspect(client, target));
  record(options, { issuer, issuanceId, admin, genesisSupply: String(genesisUnits), validators, checkedAt: new Date().toISOString() });
  fs.rmSync(path.resolve(options['key-file']));
  return console.log(`\nDone. The key file was deleted. Commit ${path.relative(process.cwd(), options.records)}. Next:
  1. On the other chain's token, propose chain ${network.chainId} with type 3 (TAGGED20), and its bridge as minter
  2. Two days later, activate both, then pair that bridge once with setCounterpart. Bridge and token are the same
     party here, the issuing account ${issuer}`);
}

function report(checks) {
  for (const [label, passed] of checks) console.log(`  ${passed ? 'ok  ' : 'FAIL'} ${label}`);
  if (checks.some(([, passed]) => !passed)) refuse('This is not what was intended. Do not use it.');
}

export async function main(argv) {
  const options = readOptions(argv);
  if (options.help) {
    const text = fs.readFileSync(import.meta.filename, 'utf8').split('\n').slice(1);
    return console.log(text.slice(0, text.findIndex((line) => !line.startsWith('//'))).map((line) => line.slice(3)).join('\n'));
  }
  const client = new Client(process.env.XRPL_URL || options.network.url);
  client.apiVersion = 2;
  await client.connect();
  try { return await deploy(options, client); } finally { await client.disconnect(); }
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) {
  main(process.argv.slice(2)).catch((error) => {
    console.error(`\n${error instanceof DeployError ? error.message : error.stack}`);
    process.exitCode = 1;
  });
}
