#!/usr/bin/env node
// Makes the two accounts of XFN on the XRP Ledger and keeps their secrets in deploy/.env.
//
//   node deploy/wallet.mjs          Make both accounts, write deploy/.env and show their addresses
//   node deploy/wallet.mjs --issuer-from <file>
//                                   The same, with the issuer that deploy/vanity.c found and wrote to <file>
//   node deploy/wallet.mjs --show   Show the addresses of the accounts that are there
//   node deploy/wallet.mjs --account [testnet|mainnet]
//                                   Ask the network whether the accounts exist yet and how much XRP they hold.
//                                   Reads only. Without a network it asks the main network.
//
// The issuer is the account whose name, with the code XFN, is the token: it creates XFN and must do nothing else.
// The deployer receives the first supply, and is the account to open a liquidity pool from.
//
// The file holds each account's secret (a "family seed", which a wallet such as Xaman imports). Only its owner can
// read it, it is not part of the repository, and this script never overwrites one that exists. No secret is ever
// printed.
//
// On the XRP Ledger an account exists once XRP has been sent to its address.
import fs from 'node:fs';
import path from 'node:path';
import { Wallet, dropsToXrp } from 'xrpl';
import { DeployError, ask, connect, refuse, run } from './ledger.mjs';

export const ROLES = ['issuer', 'deployer'];
const nameOf = (role) => `XFN_${role.toUpperCase()}_SEED`;
export const envFile = () => process.env.XFN_DEPLOY_ENV || path.resolve(import.meta.dirname, '.env');

const valueOf = (text, name) => text.match(new RegExp(`^${name}=(.*)$`, 'm'))?.[1].trim().replace(/^"(.*)"$/, '$1');

/**
 * The accounts in the file, as wallets that can sign: { issuer, deployer }. Undefined if there is no file. After the
 * handover the issuer's seed is useless and should be deleted from the file, so a role may be missing.
 */
export function readWallets(file = envFile()) {
  if (!fs.existsSync(file)) return undefined;
  if (fs.statSync(file).mode & 0o077) refuse(`${file} must be readable by you alone (mode 600)`);
  const text = fs.readFileSync(file, 'utf8');
  const wallets = {};
  for (const role of ROLES) {
    const seed = valueOf(text, nameOf(role));
    if (!seed) continue;
    try { wallets[role] = Wallet.fromSeed(seed); } catch { refuse(`${nameOf(role)} in ${file} is not a seed`); }
  }
  if (wallets.issuer && wallets.issuer.classicAddress === wallets.deployer?.classicAddress) refuse(`${file} has the same account twice`);
  return wallets;
}

/** The accounts of the file, which must have every one of `roles`. */
export function needWallets(file = envFile(), roles = ROLES) {
  const wallets = readWallets(file) ?? refuse(`There is no ${file}. Make it with: node deploy/wallet.mjs`);
  for (const role of roles) if (!wallets[role]) refuse(`${file} has no ${nameOf(role)}`);
  return wallets;
}

/** The issuer that deploy/vanity.c wrote to `file`: its seed has to give the address the file names. */
function foundIssuer(file) {
  if (!fs.existsSync(file)) refuse(`There is no ${file}`);
  if (fs.statSync(file).mode & 0o077) refuse(`${file} must be readable by you alone (mode 600)`);
  const text = fs.readFileSync(file, 'utf8');
  let wallet;
  try { wallet = Wallet.fromSeed(valueOf(text, nameOf('issuer'))); } catch { refuse(`${file} has no seed in ${nameOf('issuer')}`); }
  if (wallet.classicAddress !== /^# issuer address: (\S+)$/m.exec(text)?.[1]) refuse(`The seed in ${file} is not of the address the file names`);
  return wallet;
}

/**
 * Writes two new accounts to the file, for its owner alone. Refuses if the file exists. Returns the addresses.
 * With `issuerFile` the issuer is the one deploy/vanity.c found, and only the deployer is new.
 */
export function makeWallets(file = envFile(), issuerFile = undefined) {
  if (fs.existsSync(file)) refuse(`${file} exists already. Nothing was changed.`);
  const made = { issuer: issuerFile ? foundIssuer(issuerFile) : Wallet.generate(), deployer: Wallet.generate() };
  const text = [
    '# The accounts of XFN on the XRP Ledger. Keep this file secret and backed up.',
    '# Whoever has the issuer\'s seed can create XFN, until the issuer is handed to its signers (deploy/handover.mjs).',
    ...ROLES.flatMap((role) => [`# ${role} address: ${made[role].classicAddress}`, `${nameOf(role)}=${made[role].seed}`]),
    '',
  ].join('\n');
  // "wx" fails if the file appeared meanwhile, so nothing is ever overwritten.
  fs.writeFileSync(file, text, { mode: 0o600, flag: 'wx' });
  return Object.fromEntries(ROLES.map((role) => [role, made[role].classicAddress]));
}

const show = (addresses) => ROLES.map((role) => `${role.padEnd(9)} ${addresses[role]}`).join('\n');

export async function main(argv) {
  if (argv.includes('--account')) {
    const wallets = needWallets(envFile(), []);
    const named = argv[argv.indexOf('--account') + 1] ?? 'mainnet';
    const client = await connect(named);
    try {
      for (const role of ROLES.filter((name) => wallets[name])) {
        const address = wallets[role].classicAddress;
        const info = await ask(client, { command: 'account_info', account: address });
        console.log(`${role.padEnd(9)} ${address}  ${info ? `holds ${dropsToXrp(info.account_data.Balance)} XRP` : 'no account yet: send XRP to this address'}`);
      }
    } finally { await client.disconnect(); }
  } else if (argv.includes('--show')) {
    const wallets = needWallets(envFile(), []);
    console.log(show(Object.fromEntries(ROLES.map((role) => [role, wallets[role]?.classicAddress ?? '(no seed in the file)']))));
  } else if (argv.length && !(argv.length === 2 && argv[0] === '--issuer-from')) {
    refuse('Usage: wallet.mjs [--issuer-from <file> | --show | --account [testnet|mainnet]]');
  } else {
    const addresses = makeWallets(envFile(), argv[1]);
    console.log(`Made ${envFile()}\n\n${show(addresses)}\n\nSend XRP to both addresses: that creates the accounts.\n`
      + (argv[1] ? `The issuer's seed is in the new file now. Delete ${argv[1]}.\n` : '')
      + 'The plan shows how much each needs: node deploy/deploy.mjs mainnet');
  }
}

export { DeployError };
if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) run(main);
