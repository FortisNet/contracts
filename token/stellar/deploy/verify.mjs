#!/usr/bin/env node
// Checks XFN on Stellar against this repository. Reads only and needs no key. See "Checking it" in ../README.md.
//
//   node deploy/verify.mjs mainnet
//   node deploy/verify.mjs mainnet --admin G... --bridge C...   fail unless these are the administrator and bridge
//   node deploy/verify.mjs mainnet --bridge none                fail if any bridge can mint
//
// It takes the addresses from deployments.json, builds the contracts here and compares them with the code on the
// network, and reads back everything that is permanent: the locked issuer and its flags and home domain, who
// administers the asset, and that no more XFN exists than the controller has minted. What governance can change
// is shown as it is now, without judging it.
//
// It needs Node.js 22+, Rust and the Stellar CLI 30+. The CLI only simulates calls here, which needs an account
// that exists but no signature: the issuer account serves, locked as it is.
import fs from 'node:fs';
import path from 'node:path';
import { parseArgs } from 'node:util';
import {
  DeployError, NETWORKS, build, horizon, isLocked, issued, read, recorded, report, show, stellar,
} from './deploy.mjs';
import { HOME_DOMAIN, checkLive } from './metadata.mjs';

const UNIT = 1_000_000n;
const MAX_SUPPLY = 2_000_000_000n * UNIT;
const refuse = (message) => { throw new DeployError(message); };
const xfn = (units) => `${(Number(BigInt(units)) / Number(UNIT)).toLocaleString('en-US', { maximumFractionDigits: 6 })} XFN`;

function readOptions(argv) {
  const { values, positionals } = parseArgs({
    args: argv, allowPositionals: true, strict: true,
    options: {
      admin: { type: 'string' }, bridge: { type: 'string' }, wasm: { type: 'string' },
      records: { type: 'string', default: path.join(import.meta.dirname, 'deployments.json') },
    },
  });
  const [networkName, ...rest] = positionals;
  if (!Object.hasOwn(NETWORKS, networkName ?? '') || rest.length) refuse('Usage: verify.mjs <testnet|mainnet> [--admin G...] [--bridge C...|none]');
  if (values.wasm && networkName !== 'local') refuse('--wasm is only for tests');
  return { ...values, networkName, network: NETWORKS[networkName] };
}

export async function main(argv) {
  const options = readOptions(argv);
  const { token: entry, bridge } = recorded(options);
  if (!entry?.controller) refuse(`deployments.json has no XFN on ${options.networkName}`);
  const { issuer, token, controller } = entry;
  // Simulations are made in the issuer's name; nothing is signed or sent.
  options.deployer = issuer;
  console.log(`XFN on ${options.networkName}: asset XFN:${issuer}\n  asset contract ${token}\n  controller     ${controller}\n`);

  const account = await horizon(options, `/accounts/${issuer}`);
  if (!account) refuse('The issuer account does not exist on this network');
  const config = read(options, controller, 'config');
  const [existing, supply] = [await issued(options, issuer), BigInt(config.supply)];
  const published = options.networkName !== 'mainnet' || await checkLive(issuer).then(() => true, (error) => error.message);

  console.log('What is checked');
  const checks = [
    ['the controller\'s code is exactly this build', stellar(options, 'contract', 'info', 'hash', '--contract-id', controller) === build(options, 'controller').hash],
    ['nobody can sign for the issuer', isLocked(account)],
    ['XFN cannot be frozen or taken back', Object.values(account.flags).every((on) => !on)],
    [`the issuer's home domain is ${HOME_DOMAIN}`, account.home_domain === HOME_DOMAIN],
    [`the asset's info file is online${published === true ? '' : `: ${published}`}`, published === true],
    ['the controller administers the asset', read(options, token, 'admin') === controller],
    ['the asset is XFN with 7 decimals', read(options, token, 'symbol') === 'XFN' && read(options, token, 'decimals') === 7],
    ['the controller is for this asset and issuer', config.token === token && config.issuer === issuer],
    ['the genesis supply is the one in the records, and goes to the account in the records',
      config.genesis_recipient === entry.admin && (config.pending_genesis === entry.genesisSupply || config.pending_genesis === '0')],
    // Holders can burn, so less may exist than the controller counts, but never more.
    ['no more XFN exists than the controller has minted', existing <= supply * 10n],
    ['no more XFN is minted than the cap', supply + BigInt(config.pending_genesis) <= MAX_SUPPLY],
    ['the bridge fee is within its limit of 2%', config.bridge_fee_bps <= 200],
    ...(options.admin ? [[`the administrator is ${options.admin}`, config.admin === options.admin]] : []),
    ...(options.bridge ? [[`the bridge that can mint is ${options.bridge}`, (config.bridge_minter ?? 'none') === options.bridge]] : []),
  ];
  if (bridge?.address) {
    const state = read(options, bridge.address, 'config');
    checks.push(
      ['the recorded bridge\'s code is exactly this build', stellar(options, 'contract', 'info', 'hash', '--contract-id', bridge.address) === build(options, 'bridge').hash],
      ['the recorded bridge uses this controller and asset', state.controller === controller && state.token === token],
    );
  }
  let failed = false;
  try { report(checks); } catch (error) { if (!(error instanceof DeployError)) throw error; failed = true; }

  console.log('\nWhat may change, as it is now');
  show([
    ['Administrator', config.admin === entry.admin ? `${config.admin}, as at deployment` : config.admin],
    ['Pauser', config.pauser],
    ['Bridge', config.bridge_minter ? `${config.bridge_minter}${config.bridge_minter === bridge?.address ? ', the one in the records' : ''}` : 'none appointed: nobody can mint'],
    ['Bridge mints', `${config.paused ? 'PAUSED' : 'not paused'}, at most ${xfn(config.max_bridge_mint)} in one mint`],
    ['Bridge fee', config.bridge_fee_bps ? `${config.bridge_fee_bps / 100}% to ${config.treasury}` : '0%'],
    ['Genesis supply', config.pending_genesis === '0' ? `${xfn(entry.genesisSupply)}, minted` : `${xfn(config.pending_genesis)}, NOT minted yet`],
    ['Minted', `${xfn(supply)} of ${xfn(MAX_SUPPLY)}, by the controller's count`],
    ['In existence', `${xfn(existing / 10n)}; the difference is what holders burned themselves`],
  ]);
  if (failed) refuse('\nThis is not the XFN of this repository, or it is not in order. Do not rely on it.');
  console.log('\nEvery check passed.');
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) {
  main(process.argv.slice(2)).catch((error) => {
    console.error(error instanceof DeployError || error.code?.startsWith('ERR_PARSE_ARGS') ? error.message : error.stack);
    process.exitCode = 1;
  });
}
