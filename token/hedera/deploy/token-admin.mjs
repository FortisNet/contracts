#!/usr/bin/env node
// The admin key of XFN on Hedera: sets the token's metadata field, moves the key to a multisig, and removes it.
// See "The token's admin key" in ../README.md.
//
//   node deploy/token-admin.mjs status testnet
//   node deploy/token-admin.mjs metadata testnet --broadcast
//   node deploy/token-admin.mjs handover testnet --keys KEY,KEY,KEY --threshold 2 --broadcast
//   node deploy/token-admin.mjs remove testnet --broadcast
//   XFN_SIGNER_KEY=... node deploy/token-admin.mjs sign testnet 0.0.SCHEDULE --payer 0.0.ACCOUNT
//
// The admin key is outside the controller and stronger than it: its holder can rename or delete the token, move
// its treasury and replace the supply key. At deployment it is the key of deploy/.env. It is meant to be moved
// to a multisig soon and removed in the end; once removed it can never be set again.
//
// This script does not repair a token. Moving the treasury and the supply key to a new contract is a different
// transaction with its own conditions; see "Repairing with it" in ../README.md.
//
// `metadata` is signed by the key of deploy/.env and takes effect at once. `handover` and `remove` need several
// people, so they make a scheduled transaction: it waits on the network, for up to a week where the network
// allows, and runs by itself when enough keys have signed. A handover needs the key that holds the token now and
// enough of the new keys to meet their threshold; a removal needs the keys that hold the token now. Each signer
// runs `sign` with their key in XFN_SIGNER_KEY, or sends a ScheduleSign for the schedule with any other tool.
//
// --keys takes Hedera public keys as wallets show them (DER-encoded hex, starting with 302). Nothing is sent
// without --broadcast, and on mainnet it is confirmed in the terminal.
import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline/promises';
import { parseArgs } from 'node:util';
import * as H from '@hiero-ledger/sdk';
import { DeployError, NETWORKS, mirror, readRecords } from './deploy.mjs';
import { METADATA_URL } from './metadata.mjs';
import { readWallet } from './wallet.mjs';

const LIFETIME_DAYS = 7;
const refuse = (message) => { throw new DeployError(message); };

// ---------------------------------------------------------------- what the mirror node says

/** The link in the token's metadata field, as text; empty when it is not set. The mirror node gives base64. */
export const metadataOf = (token) => Buffer.from(token.metadata ?? '', 'base64').toString();

/** A key as the mirror node reports it, in words, and as the hex to compare it by. Null when there is none. */
export function describeKey(key) {
  if (!key) return null;
  const kind = { ECDSA_SECP256K1: 'one ECDSA key', ED25519: 'one Ed25519 key' }[key._type] ?? 'several keys (a list or threshold key)';
  return { kind, hex: String(key.key).toLowerCase(), single: key._type !== 'ProtobufEncoded' };
}

// ---------------------------------------------------------------- transactions, for any client

async function send(client, transaction, ...keys) {
  transaction.freezeWith(client);
  for (const key of keys) await transaction.sign(key);
  const response = await transaction.execute(client);
  const receipt = await response.getReceipt(client);
  return { id: response.transactionId.toString(), status: receipt.status.toString(), receipt };
}

/** Sets the token's metadata field to the link of the published metadata. Signed by the admin key. */
export async function setTokenMetadata(client, tokenId, adminKey) {
  const update = new H.TokenUpdateTransaction().setTokenId(tokenId).setMetadata(Buffer.from(METADATA_URL));
  return send(client, update, adminKey);
}

/** A threshold key of these public keys. */
export const thresholdKey = (publicKeys, threshold) => new H.KeyList(publicKeys, threshold);

/**
 * Schedules a change of the token's admin key: to `newKey`, or its removal when `newKey` is null. The schedule
 * waits for signatures for a week if the network allows that, and for the network's default time if not.
 */
export async function scheduleAdminKey(client, tokenId, newKey, memo) {
  const make = (days) => {
    const update = new H.TokenUpdateTransaction().setTokenId(tokenId).setAdminKey(newKey ?? new H.KeyList());
    const schedule = new H.ScheduleCreateTransaction().setScheduledTransaction(update).setScheduleMemo(memo);
    if (days) schedule.setExpirationTime(H.Timestamp.fromDate(new Date(Date.now() + days * 86_400_000)));
    return schedule;
  };
  let sent;
  try { sent = await send(client, make(LIFETIME_DAYS)); } catch { sent = await send(client, make(0)); }
  return { id: sent.id, scheduleId: sent.receipt.scheduleId.toString() };
}

/** Adds a key's signature to a schedule. Returns the status: NO_NEW_VALID_SIGNATURES if the key is not asked for. */
export async function signSchedule(client, scheduleId, key) {
  try {
    return (await send(client, new H.ScheduleSignTransaction().setScheduleId(scheduleId), key)).status;
  } catch (error) {
    if (error.status) return error.status.toString();
    throw error;
  }
}

/** Whether a schedule has run, and until when it waits. */
export async function scheduleState(client, scheduleId) {
  const info = await new H.ScheduleInfoQuery().setScheduleId(scheduleId).execute(client);
  return {
    executed: Boolean(info.executed), deleted: Boolean(info.deleted),
    expires: info.expirationTime?.toDate() ?? null, signatures: info.signers?.toArray?.().length ?? 0,
  };
}

/** A client that pays from the account of deploy/.env. */
export async function clientOf(networkName, wallet) {
  if (networkName === 'local') refuse('Native Hedera transactions need testnet or mainnet');
  const payer = (await mirror(NETWORKS[networkName], `accounts/${wallet.address}`))?.account;
  if (!payer) refuse(`${wallet.address} has no account on ${networkName} yet. Send it HBAR first.`);
  const key = H.PrivateKey.fromStringECDSA(wallet.key);
  return { client: H.Client.forName(networkName).setOperator(payer, key), key, payer };
}

// ---------------------------------------------------------------- the command line

function publicKey(text) {
  try { return H.PublicKey.fromString(text.trim()); } catch { return refuse(`Not a Hedera public key: ${text}`); }
}

function signerKey() {
  const text = process.env.XFN_SIGNER_KEY;
  if (!text) refuse('Put the key that signs in XFN_SIGNER_KEY (DER-encoded hex, as wallets export it)');
  try { return H.PrivateKey.fromStringDer(text.trim().replace(/^0x/, '')); } catch { return refuse('XFN_SIGNER_KEY is not a DER-encoded Hedera private key'); }
}

async function confirmMainnet(networkName, what) {
  if (networkName !== 'mainnet') return;
  if (!process.stdin.isTTY) refuse('A mainnet transaction has to be confirmed in a terminal');
  const terminal = readline.createInterface({ input: process.stdin, output: process.stdout });
  const answer = await terminal.question(`\nType mainnet to ${what}: `);
  terminal.close();
  if (answer.trim() !== 'mainnet') refuse('Not confirmed; nothing was sent');
}

async function tokenOf(networkName, records) {
  const entry = readRecords(records)[networkName]?.controller;
  if (!entry?.tokenId) refuse(`${records} has no token on ${networkName}`);
  const token = await mirror(NETWORKS[networkName], `tokens/${entry.tokenId}`);
  if (!token) refuse(`The mirror node does not know token ${entry.tokenId}`);
  return token;
}

const ownWallet = () => readWallet(process.env.XFN_DEPLOY_ENV || undefined)
  ?? refuse('There is no deploy/.env. Its account pays for these transactions.');

function show(networkName, token) {
  const key = describeKey(token.admin_key);
  console.log([
    `XFN on ${networkName}: token ${token.token_id}`,
    `  Admin key        ${key ? `${key.kind}: ${key.hex}` : 'none: nobody can change the token'}`,
    `  Metadata field   ${metadataOf(token) || 'not set'}`,
    `  Memo             ${token.memo}`,
  ].join('\n'));
  return key;
}

export async function main(argv) {
  const { values, positionals } = parseArgs({
    args: argv, allowPositionals: true, strict: true,
    options: {
      broadcast: { type: 'boolean', default: false },
      keys: { type: 'string' },
      threshold: { type: 'string' },
      payer: { type: 'string' },
      records: { type: 'string', default: path.join(import.meta.dirname, 'deployments.json') },
    },
  });
  const [command, networkName, scheduleId, ...rest] = positionals;
  const commands = ['status', 'metadata', 'handover', 'remove', 'sign'];
  if (!commands.includes(command) || !Object.hasOwn(NETWORKS, networkName ?? '') || rest.length
    || (command === 'sign') !== Boolean(scheduleId)) {
    refuse('Usage: token-admin.mjs <status|metadata|handover|remove> <testnet|mainnet> [--broadcast]\n'
      + '       token-admin.mjs sign <testnet|mainnet> <schedule ID> [--payer ACCOUNT]');
  }
  const token = await tokenOf(networkName, values.records);
  const key = show(networkName, token);
  if (command === 'status') return;

  if (command === 'sign') {
    if (!/^\d+\.\d+\.\d+$/.test(scheduleId)) refuse('The schedule is named by its ID, such as 0.0.1234');
    const signer = signerKey();
    // The signer's own account pays if named; otherwise the account of deploy/.env does.
    const paying = values.payer
      ? { client: H.Client.forName(networkName).setOperator(values.payer, signer) }
      : await clientOf(networkName, ownWallet());
    try {
      const status = await signSchedule(paying.client, scheduleId, signer);
      const state = await scheduleState(paying.client, scheduleId);
      console.log(`\nSigned schedule ${scheduleId}: ${status}`);
      console.log(state.executed ? 'It has run: enough keys have signed.'
        : `It waits for more signatures${state.expires ? ` until ${state.expires.toISOString()}` : ''}.`);
    } finally { paying.client.close(); }
    return;
  }

  if (!key) refuse('The token has no admin key. Nothing about it can be changed.');
  let newKey = null;
  let plan;
  if (command === 'metadata') {
    if (metadataOf(token) === METADATA_URL) return console.log('\nThe metadata field is set already.');
    if (!key.single) refuse('The admin key is no longer a single key. Its holders set the metadata with their own tools.');
    plan = `set the metadata field to ${METADATA_URL}`;
  } else if (command === 'handover') {
    const keys = (values.keys ?? '').split(',').filter(Boolean).map(publicKey);
    const threshold = Number(values.threshold);
    if (keys.length < 2 || new Set(keys.map(String)).size !== keys.length) refuse('--keys takes two or more different public keys');
    if (!Number.isInteger(threshold) || threshold < 2 || threshold > keys.length) refuse(`--threshold is from 2 to ${keys.length}`);
    newKey = thresholdKey(keys, threshold);
    plan = `move the admin key to ${threshold} of these ${keys.length} keys:\n    ${keys.join('\n    ')}`;
  } else {
    plan = 'remove the admin key for good. Nobody can change the token afterwards, and no key can be set again';
  }
  console.log(`\nPlan: ${plan}`);
  if (!values.broadcast) return console.log('\nNothing was sent. Add --broadcast to send it.');

  const wallet = ownWallet();
  await confirmMainnet(networkName, command === 'remove' ? 'remove the admin key for good' : plan.split(':')[0]);
  const { client, key: ownKey } = await clientOf(networkName, wallet);
  try {
    if (command === 'metadata') {
      const sent = await setTokenMetadata(client, token.token_id, ownKey);
      if (sent.status !== 'SUCCESS') refuse(`Transaction ${sent.id} ended as ${sent.status}`);
      return console.log(`\nSet the metadata field in transaction ${sent.id}.`);
    }
    const scheduled = await scheduleAdminKey(client, token.token_id, newKey, `XFN admin key: ${command} ${new Date().toISOString()}`);
    // The account that makes a schedule signs it by doing so. That counts only while its key is the admin key.
    const state = await scheduleState(client, scheduled.scheduleId);
    console.log(`\nSchedule ${scheduled.scheduleId} made in transaction ${scheduled.id}, and signed by the account of deploy/.env.`);
    console.log(state.executed ? 'It has run already.'
      : `It runs when enough keys have signed${state.expires ? `, and lapses at ${state.expires.toISOString()}` : ''}.\n`
        + `Each signer: XFN_SIGNER_KEY=... node deploy/token-admin.mjs sign ${networkName} ${scheduled.scheduleId}`);
  } finally { client.close(); }
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) {
  try {
    await main(process.argv.slice(2));
  } catch (error) {
    console.error(error instanceof DeployError || error.code?.startsWith('ERR_PARSE_ARGS') ? `Stopped: ${error.message}` : error);
    process.exitCode = 1;
  }
}
