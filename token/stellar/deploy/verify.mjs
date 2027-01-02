#!/usr/bin/env node
// Checks XFN on Stellar against this repository. Reads only and needs no key. See "Checking it" in ../README.md.
//
//   node deploy/verify.mjs mainnet
//   node deploy/verify.mjs mainnet --admin G... --bridge C...   fail unless these are the administrator and bridge
//   node deploy/verify.mjs mainnet --bridge none                fail if any bridge can mint
//
// It takes the addresses and the code's hash from deployments.json and reads back everything that is permanent:
// that the code on the network is the recorded one, the locked issuer and its flags and home domain, who
// administers the asset, and that no more XFN exists than the controller has minted. What governance can change
// is shown as it is now, without judging it.
//
// The contracts cannot be upgraded, so the recorded hash stays the measure for good. The script also builds this
// checkout and says whether it gives the same code; years on it may not, because the repository has moved on, and
// the record names the commit that does. --no-build skips that and needs no Rust.
//
// It needs Node.js 22+ and the Stellar CLI 30+. The CLI only simulates calls here, which needs an account that
// exists but no signature: the issuer account serves, locked as it is.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { parseArgs } from 'node:util';
import {
  DeployError, NETWORKS, attestations, build, horizon, isLocked, issued, read, recorded, report, show, signed, stellar,
} from './deploy.mjs';
import { HOME_DOMAIN, checkLive, isAccount, isContract } from './metadata.mjs';

const UNIT = 1_000_000n;
const MAX_SUPPLY = 2_000_000_000n * UNIT;
const refuse = (message) => { throw new DeployError(message); };
/** An amount with `decimals` places, exactly: the protocol counts in 6, Stellar in 7. */
function amount(units, decimals) {
  const text = BigInt(units).toString().padStart(decimals + 1, '0');
  const whole = text.slice(0, -decimals).replace(/\B(?=(\d{3})+$)/g, ',');
  return `${whole}.${text.slice(-decimals)} XFN`;
}
const xfn = (units) => amount(units, 6);
const stellarXfn = (units) => amount(units, 7);

function readOptions(argv) {
  const { values, positionals } = parseArgs({
    args: argv, allowPositionals: true, strict: true,
    options: {
      admin: { type: 'string' }, bridge: { type: 'string' }, wasm: { type: 'string' }, 'no-build': { type: 'boolean', default: false },
      records: { type: 'string', default: path.join(import.meta.dirname, 'deployments.json') },
    },
  });
  const [networkName, ...rest] = positionals;
  if (!Object.hasOwn(NETWORKS, networkName ?? '') || rest.length) refuse('Usage: verify.mjs <testnet|mainnet> [--admin G...] [--bridge C...|none]');
  if (values.wasm && networkName !== 'local') refuse('--wasm is only for tests');
  if (values.admin && !isAccount(values.admin) && !isContract(values.admin)) refuse('--admin must be an account (G...) or contract (C...), typed exactly');
  if (values.bridge && values.bridge !== 'none' && !isContract(values.bridge)) refuse('--bridge must be a contract (C...), typed exactly, or none');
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

  const code = (contract) => stellar(options, 'contract', 'info', 'hash', '--contract-id', contract);
  const onNetwork = { controller: code(controller), ...(bridge?.address ? { bridge: code(bridge.address) } : {}) };

  console.log('What is checked');
  const checks = [
    ['the controller\'s code is the one in the records', Boolean(entry.wasmHash) && onNetwork.controller === entry.wasmHash],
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
      ['the recorded bridge\'s code is the one in the records', Boolean(bridge.wasmHash) && onNetwork.bridge === bridge.wasmHash],
      ['the recorded bridge uses this controller and asset', state.controller === controller && state.token === token],
    );
  }
  let failed = false;
  try { report(checks); } catch (error) { if (!(error instanceof DeployError)) throw error; failed = true; }

  // SEP-55: the contract names its repository, and GitHub says which commit of it the code was built from. Three
  // answers are kept apart: GitHub has an attestation, its signature holds, and either could not be asked.
  console.log('\nWhat GitHub attests of that code');
  const folder = fs.mkdtempSync(path.join(os.tmpdir(), 'xfn-verify-'));
  // A test network's build is made on the spot and never attested.
  for (const [name, hash] of options.networkName === 'local' && !process.env.XFN_ATTESTATION_API ? [] : Object.entries(onNetwork)) {
    const record = name === 'controller' ? entry : bridge;
    let builds;
    try { builds = await attestations(hash); } catch (error) {
      console.log(`  ??   the ${name}: could not be asked. ${error.message}`);
      continue;
    }
    if (!builds.length) {
      console.log(`  NO   the ${name}: GitHub has no attestation of a release build with this hash`);
      continue;
    }
    for (const found of builds) console.log(`  yes  the ${name}: built by the release workflow from commit ${found.commit} (${found.ref})`);
    // The signature is checked on the file itself, as the network holds it.
    const found = builds.find((b) => b.commit === record.attestedBuild?.commit) ?? builds[0];
    try {
      const file = path.join(folder, `${name}.wasm`);
      stellar(options, 'contract', 'fetch', '--id', name === 'controller' ? controller : bridge.address, '--out-file', file);
      signed(file, found);
      console.log(`  yes  the ${name}: the signature of the attestation for ${found.ref} holds`);
    } catch (error) {
      console.log(`  ${/not accepted/.test(error.message) ? 'NO  ' : '??  '} the ${name}: ${error.message.split('\n').join(' ')}`);
    }
  }
  fs.rmSync(folder, { recursive: true });

  if (!options['no-build']) {
    console.log('\nWhether this checkout builds that code');
    const same = Object.entries(onNetwork).map(([name, hash]) => [name, build(options, name).hash === hash]);
    for (const [name, ok] of same) console.log(`  ${ok ? 'yes ' : 'NO  '} the ${name}`);
    if (same.some(([, ok]) => !ok)) {
      console.log(`  The source has changed since the deployment. To build the deployed code, check out commit ${entry.commit}`
        + `${bridge?.commit && bridge.commit !== entry.commit ? ` (the bridge: ${bridge.commit})` : ''}.`);
    }
  }

  const transactions = Object.entries({ ...entry.transactions, ...(bridge?.transactions ?? {}) }).filter(([, value]) => value);
  if (transactions.length) {
    console.log('\nThe transactions of the deployment, from the records');
    const names = {
      homeDomain: 'Home domain set', controller: 'Controller deployed', assetHandover: 'Asset handed to the controller',
      issuerLock: 'Issuer locked', genesis: 'Genesis supply minted', bridge: 'Bridge deployed',
    };
    show(transactions.map(([name, value]) => [names[name] ?? name,
      typeof value === 'string' ? value : `${value.hash}, ledger ${value.ledger}, ${value.time}`]).map(([name, value]) => [name.padEnd(30), value]));
  }

  console.log('\nWhat may change, as it is now');
  show([
    ['Administrator', config.admin === entry.admin ? `${config.admin}, as at deployment` : config.admin],
    ['Pauser', config.pauser],
    ['Bridge', config.bridge_minter ? `${config.bridge_minter}${config.bridge_minter === bridge?.address ? ', the one in the records' : ''}` : 'none appointed: nobody can mint'],
    ['Bridge mints', `${config.paused ? 'PAUSED' : 'not paused'}, at most ${xfn(config.max_bridge_mint)} in one mint`],
    ['Bridge fee', config.bridge_fee_bps ? `${config.bridge_fee_bps / 100}% to ${config.treasury}` : '0%'],
    ['Genesis supply', config.pending_genesis === '0' ? `${xfn(entry.genesisSupply)}, minted` : `${xfn(config.pending_genesis)}, NOT minted yet`],
    ['Minted', `${xfn(supply)} of ${xfn(MAX_SUPPLY)}, by the controller's count`],
    // Stellar counts in seven decimals; the controller and the bridge in six.
    ['In existence', `${stellarXfn(existing)} on the ledger`],
    ['Burned by holders', `${stellarXfn(supply * 10n - existing)}, which the controller's count does not subtract`],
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
