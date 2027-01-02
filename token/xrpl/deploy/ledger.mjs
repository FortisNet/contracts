// What the deploy scripts share: the networks, reading and sending on the ledger, and the deployment record.
import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline/promises';
import { Client } from 'xrpl';
import { CHAIN_IDS, MAX_SUPPLY } from '../../protocol/protocol.mjs';
import { CURRENCY, issuerFaults, supplyOf, unitsOf, unitsRoundedUp } from '../src/xfn.mjs';

export const NETWORKS = {
  mainnet: { chainId: CHAIN_IDS.xrpl.mainnet, url: 'wss://s1.ripple.com', networkId: 0 },
  testnet: { chainId: CHAIN_IDS.xrpl.testnet, url: 'wss://s.altnet.rippletest.net:51233', networkId: 1 },
  // For ../integration. A standalone server closes a ledger only when it is told to, and has no network number.
  local: { chainId: CHAIN_IDS.xrpl.testnet, url: 'ws://127.0.0.1:6006', standalone: true },
};
export const RECORDS = path.join(import.meta.dirname, 'deployments.json');
export const UNIT = 1_000_000n;

export class DeployError extends Error {}
export const refuse = (message) => { throw new DeployError(message); };

export function networkOf(name) {
  if (!Object.hasOwn(NETWORKS, name ?? '')) refuse('The network must be testnet or mainnet');
  return NETWORKS[name];
}

/**
 * Connects, and makes sure the server is on the network that was named. A public network must say its number: a
 * server that does not is refused, so a wrong address in XRPL_URL can never pass for the main network.
 */
export async function connect(networkName) {
  const network = networkOf(networkName);
  const client = new Client(process.env.XRPL_URL || network.url);
  client.apiVersion = 2;
  await client.connect();
  try {
    const { info } = (await client.request({ command: 'server_info' })).result;
    if (!network.standalone && info.network_id !== network.networkId) {
      refuse(`The server says it is on network ${info.network_id ?? '(none)'}, not ${networkName} (${network.networkId})`);
    }
  } catch (error) { await client.disconnect(); throw error; }
  return client;
}

/** Reads from the last validated ledger; null when there is no such thing there. */
export async function ask(client, request) {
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
  return submitBlob(client, network, blob, hash);
}

/** Sends a transaction that is signed already, such as one the signers put together. */
export async function submitBlob(client, network, blob, hash) {
  if (!network.standalone) {
    const { result } = await client.submitAndWait(blob);
    if (result.meta.TransactionResult !== 'tesSUCCESS') refuse(`${result.tx_json.TransactionType}: ${result.meta.TransactionResult}`);
    return result;
  }
  const { result } = await client.request({ command: 'submit', tx_blob: blob });
  await client.request({ command: 'ledger_accept' });
  let final;
  try { final = (await client.request({ command: 'tx', transaction: hash })).result; } catch { refuse(`Not accepted: ${result.engine_result}`); }
  if (final.meta?.TransactionResult !== 'tesSUCCESS') refuse(`${final.tx_json?.TransactionType}: ${final.meta?.TransactionResult ?? result.engine_result}`);
  return final;
}

/** On the main network, asks for a word to be typed. Nothing irreversible happens there without it. */
export async function confirm(networkName, question, word) {
  if (networkName !== 'mainnet') return;
  if (!process.stdin.isTTY) refuse('On the main network this has to be confirmed in a terminal');
  const terminal = readline.createInterface({ input: process.stdin, output: process.stdout });
  const answer = await terminal.question(`\n${question} Type ${word} to continue: `);
  terminal.close();
  if (answer.trim() !== word) refuse('Not confirmed; stopped here');
}

export const readRecords = (file = RECORDS) => (fs.existsSync(file) ? JSON.parse(fs.readFileSync(file, 'utf8')) : {});

/** Adds to what is recorded for a network, and writes it at once, so a run that stops leaves what it did. */
export function record(file, networkName, entry) {
  const records = readRecords(file);
  records[networkName] = { ...records[networkName], ...entry, transactions: { ...records[networkName]?.transactions, ...entry.transactions } };
  fs.writeFileSync(`${file}.tmp`, `${JSON.stringify(records, null, 2)}\n`);
  fs.renameSync(`${file}.tmp`, file);
  return records[networkName];
}

const signersOf = (list) => (list?.SignerEntries ?? []).map(({ SignerEntry: e }) => e.Account).sort();

/**
 * Everything on the ledger that says what XFN is and who controls it, read in one validated ledger:
 * the issuer's settings, what it owns, who signs for it, and the supply.
 */
export async function state(client, issuer) {
  const { ledger_index: ledger } = (await client.request({ command: 'ledger', ledger_index: 'validated' })).result;
  const at = { ledger_index: ledger };
  const info = await ask(client, { command: 'account_info', account: issuer, signer_lists: true, ...at });
  if (!info) return null;
  const owned = async (type) => {
    const all = [];
    let marker;
    do {
      const page = await ask(client, { command: 'account_objects', account: issuer, type, limit: 400, marker, ...at });
      all.push(...page.account_objects);
      marker = page.marker;
    } while (marker);
    return all;
  };
  const [list] = info.signer_lists ?? [];
  const balances = await ask(client, { command: 'gateway_balances', account: issuer, ...at });
  return {
    ledger, info, faults: issuerFaults(info), owns: info.account_data.OwnerCount, tickets: (await owned('ticket')).length,
    masterKey: !info.account_flags.disableMasterKey, signers: signersOf(list), quorum: list?.SignerQuorum ?? 0,
    supply: supplyOf(balances), others: Object.keys({ ...balances.obligations, ...balances.locked }).filter((code) => code !== CURRENCY),
  };
}

/**
 * The checks that hold for XFN at every moment of its life, as [label, passed] pairs. `s` is from `state`.
 * What an account owns counts against its reserve, so the count shows anything beyond the signer list and the
 * tickets of registered transfers: an offer, a delegation to another account, a token of another kind.
 */
export function soundness(s) {
  return [
    ['the issuer\'s settings are the intended ones', s.faults.length === 0, s.faults.join('; ')],
    ['the issuer owns nothing but its signer list and its tickets', s.owns === (s.signers.length ? 1 : 0) + s.tickets,
      `owns ${s.owns}, of which ${s.tickets} tickets`],
    ['the issuer issues XFN and nothing else', s.others.length === 0, s.others.join(', ')],
    ['no more XFN exists than the cap of 2,000,000,000', s.supply <= MAX_SUPPLY, String(s.supply)],
    ['somebody can sign for the issuer', s.masterKey || s.signers.length > 0],
  ];
}

/** What one account holds on its XFN trust line, in units rounded up, and the line's limit. Null without one. */
export async function holding(client, issuer, account) {
  const found = await ask(client, { command: 'account_lines', account, peer: issuer });
  const line = found?.lines.find((l) => l.currency === CURRENCY);
  return line ? { units: unitsRoundedUp(line.balance), limit: unitsOf(line.limit) } : null;
}

export function report(checks) {
  for (const [label, passed, detail] of checks) console.log(`  ${passed ? 'ok  ' : 'FAIL'} ${label}${!passed && detail ? `  [${detail}]` : ''}`);
  if (checks.some(([, passed]) => !passed)) refuse('This is not what was intended. Do not use it.');
}

export const whole = (units) => (BigInt(units) / UNIT).toLocaleString('en-US');

/** Runs a script's main function and turns its refusals into one line and a failing exit code. */
export function run(main) {
  main(process.argv.slice(2)).catch((error) => {
    console.error(`\n${error instanceof DeployError ? `Stopped: ${error.message}` : error.stack}`);
    process.exitCode = 1;
  });
}

/** The comment at the top of a script, for --help. */
export function usage(file) {
  const text = fs.readFileSync(file, 'utf8').split('\n').slice(1);
  return text.slice(0, text.findIndex((line) => !line.startsWith('//'))).map((line) => line.slice(3)).join('\n');
}
