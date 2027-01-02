#!/usr/bin/env node
// Makes the two accounts of a deployment of XFN on Stellar, or shows how they stand. See "Deploy" in ../README.md.
//
//   node deploy/wallet.mjs                              Make the accounts, once
//   node deploy/wallet.mjs --account [testnet|mainnet]  Do they exist on the network yet, and what do they hold
//
// A deployment needs two accounts. The deployer pays and, unless --admin names another, administers the token.
// The issuer is the account the asset is named after; it is locked at the end, and whatever XLM it holds then
// stays in it for good.
//
// The Stellar CLI signs, so the accounts are made as identities of the CLI, `xfn-deployer` and `xfn-issuer`, which
// deploy.mjs is then given by name. Their secret keys and the 24 words each comes from are also written to .env
// next to this script, which only you can read and which is not part of the repository: keep a copy of it
// offline, and import a key or its words into a wallet from it. This script prints addresses, never a secret, and
// never overwrites a .env or an identity that is there.
//
// It needs Node.js 22+ and the Stellar CLI 30+. XFN_DEPLOY_ENV names another file than deploy/.env, for the tests.
import child from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { NETWORKS, horizon, isLocked } from './deploy.mjs';

export const IDENTITIES = { deployer: 'xfn-deployer', issuer: 'xfn-issuer' };
export class WalletError extends Error {}
const refuse = (message) => { throw new WalletError(message); };
const envFile = () => process.env.XFN_DEPLOY_ENV || path.join(import.meta.dirname, '.env');

/** Runs the CLI and returns what it prints. What it prints may be a secret, so nothing of it is shown on failure. */
function cli(...args) {
  const result = child.spawnSync('stellar', args, {
    env: { ...process.env, STELLAR_NO_UPDATE_CHECK: '1' }, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'],
  });
  if (result.error) refuse(`Could not run the Stellar CLI: ${result.error.code ?? result.error.message}`);
  if (result.status !== 0) refuse(`stellar ${args.slice(0, 2).join(' ')} failed`);
  return result.stdout.trim();
}

/** The names of the identities the CLI has. */
const known = () => cli('keys', 'ls').split('\n').map((line) => line.trim()).filter(Boolean);

/** The addresses of the two identities, or null for one that does not exist. */
export function addresses() {
  const names = known();
  return Object.fromEntries(Object.entries(IDENTITIES).map(([role, name]) => [role, names.includes(name) ? cli('keys', 'public-key', name) : null]));
}

/** Makes both identities and writes .env. Returns the two addresses. Refuses if anything of it is there already. */
export function create() {
  const file = envFile();
  if (fs.existsSync(file)) refuse(`${file} exists already. Nothing was changed.`);
  const taken = Object.values(IDENTITIES).filter((name) => known().includes(name));
  if (taken.length) refuse(`The Stellar CLI already has the ${taken.length > 1 ? 'identities' : 'identity'} ${taken.join(' and ')}. Nothing was changed.`);
  // Opened first and only if new, so that no identity is made when the file cannot be written.
  const handle = fs.openSync(file, 'wx', 0o600);
  try {
    const lines = ['# XFN on Stellar: the accounts of the deployment. Secret: whoever has this file has the accounts.',
      '# The Stellar CLI holds the same keys as the identities xfn-deployer and xfn-issuer.'];
    const made = {};
    for (const [role, name] of Object.entries(IDENTITIES)) {
      cli('keys', 'generate', name);
      made[role] = cli('keys', 'public-key', name);
      const prefix = `XFN_${role.toUpperCase()}`;
      lines.push('', `# Address: ${made[role]}`, `${prefix}_KEY=${cli('keys', 'secret', name)}`,
        `${prefix}_MNEMONIC="${cli('keys', 'secret', name, '--phrase')}"`);
    }
    fs.writeSync(handle, `${lines.join('\n')}\n`);
    return made;
  } finally {
    fs.closeSync(handle);
  }
}

/** What the network knows of `address`: null if there is no account yet. */
export async function accountOn(networkName, address) {
  const account = await horizon({ network: NETWORKS[networkName] }, `/accounts/${address}`);
  if (!account) return null;
  const xlm = account.balances.find((balance) => balance.asset_type === 'native')?.balance ?? '0';
  return { xlm, locked: isLocked(account), homeDomain: account.home_domain ?? null, subentries: account.subentry_count };
}

/** The lines to show for one account on one network. */
export function describeAccount(role, found) {
  if (!found) return ['  No account yet. Send XLM to the address; the network then makes the account.'];
  return [`  Holds        ${found.xlm} XLM`,
    ...(role === 'issuer' ? [`  Locked       ${found.locked ? 'yes: nobody can sign for it any more' : 'no'}`,
      `  Home domain  ${found.homeDomain ?? 'not set'}`] : [])];
}

async function main(argv) {
  if (argv[0] === '--account') {
    const networks = argv[1] ? [argv[1]] : ['mainnet', 'testnet'];
    if (argv.length > 2 || networks.some((name) => !['mainnet', 'testnet'].includes(name))) refuse('Usage: wallet.mjs --account [testnet|mainnet]');
    const found = addresses();
    if (!found.deployer || !found.issuer) refuse('The accounts are not made yet. Run: node deploy/wallet.mjs');
    let missing = false;
    for (const [role, address] of Object.entries(found)) {
      console.log(`${role === 'deployer' ? 'Deployer' : 'Issuer'}  ${address}   (identity ${IDENTITIES[role]})`);
      for (const name of networks) {
        const state = await accountOn(name, address);
        if (!state && argv[1]) missing = true;
        console.log(`\n${name}\n${describeAccount(role, state).join('\n')}`);
      }
      console.log('');
    }
    if (missing) process.exitCode = 1;
    return;
  }
  if (argv.length) refuse('Usage: wallet.mjs [--account [testnet|mainnet]]');
  const made = create();
  console.log(`Made two accounts for the deployment of XFN on Stellar.

Deployer  ${made.deployer}   (identity ${IDENTITIES.deployer})
Issuer    ${made.issuer}   (identity ${IDENTITIES.issuer})

Their secret keys and seed words are in ${path.relative(process.cwd(), envFile())}, which only you can read.
Keep a copy of that file offline. The Stellar CLI holds the same keys, in its own folder, and signs with them.

Next:
  1. Send XLM to both addresses. The issuer is locked at the end and keeps what it holds, so give it little.
  2. See that they arrived: node deploy/wallet.mjs --account mainnet`);
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) {
  main(process.argv.slice(2)).catch((error) => {
    console.error(error instanceof WalletError || error.name === 'DeployError' ? error.message : error.stack);
    process.exitCode = 1;
  });
}
