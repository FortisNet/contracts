#!/usr/bin/env node
// Opens the liquidity pool of XFN and XLM on Stellar from the deployer's account, once. See "Liquidity pools" in
// ../README.md.
//
//   node deploy/deployer_create_pool.mjs mainnet --xfn 1000 --xlm 1000               show the plan, send nothing
//   node deploy/deployer_create_pool.mjs mainnet --xfn 1000 --xlm 1000 --broadcast   open the pool
//
// The Stellar network has one pool for a pair of assets, and it belongs to nobody. This script gives the
// deployer's account a trustline to the pool's shares and makes the first deposit, which sets the opening price:
// --xlm divided by --xfn is what one XFN costs in XLM. Whoever holds the shares can take their part out again.
//
// It does this once. It refuses if the record already has a pool, if the pool on the network already holds
// anything, or if the account lacks the XFN, the XLM or the reserve for it. deployer_topup_pool.mjs adds more.
// A run that was interrupted after the trustline is finished by running it again.
//
// The Stellar CLI signs with the identity --deployer, xfn-deployer unless told otherwise; the script never sees a
// key. The pool goes into deployments.json, which should be committed. Needs Node.js 22+ and the Stellar CLI 30+.
import fs from 'node:fs';
import path from 'node:path';
import { parseArgs } from 'node:util';
import { DeployError, NETWORKS, record, recorded, show } from './deploy.mjs';
import {
  addressOf, amount, deposit, eventually, holdings, mustAfford, poolAddress, poolIdOf, poolOf, price, stroops, trustPool,
} from './pool.mjs';

const refuse = (message) => { throw new DeployError(message); };

export async function main(argv) {
  const { values, positionals } = parseArgs({
    args: argv, allowPositionals: true, strict: true,
    options: {
      xfn: { type: 'string' }, xlm: { type: 'string' }, deployer: { type: 'string', default: 'xfn-deployer' },
      records: { type: 'string', default: path.join(import.meta.dirname, 'deployments.json') }, broadcast: { type: 'boolean', default: false },
    },
  });
  const [networkName, ...rest] = positionals;
  if (!Object.hasOwn(NETWORKS, networkName ?? '') || rest.length) refuse('Usage: deployer_create_pool.mjs <testnet|mainnet> --xfn <amount> --xlm <amount> [--broadcast]');
  const options = { ...values, networkName, network: NETWORKS[networkName] };
  const [xfn, xlm] = [stroops(values.xfn, 'xfn'), stroops(values.xlm, 'xlm')];
  const known = recorded(options);
  if (!known.token?.checkedAt) refuse('Deploy and check the token first');
  if (known.pool) refuse(`The record already has the pool ${known.pool.address}, opened by ${known.pool.account}. Add to it with deployer_topup_pool.mjs`);
  const { issuer } = known.token;
  const account = addressOf(options, values.deployer);
  const id = poolIdOf(issuer);
  const [pool, held] = [await poolOf(options, issuer), await holdings(options, account, issuer, id)];
  if (pool && pool.id !== id) refuse('The network names this pool otherwise than this script computes. Nothing was sent');
  if (pool && (pool.xlm > 0n || pool.xfn > 0n)) refuse('This pool already holds XLM and XFN, so its price is set. Add to it with deployer_topup_pool.mjs');
  // The trustline to the shares keeps a reserve for two entries, unless an interrupted run opened it already.
  mustAfford(held, xlm, xfn, held.shares === null ? 2 : 0);

  console.log('Plan');
  show([
    ['network', networkName], ['pool', `${poolAddress(id)}, XLM and XFN:${issuer}, fee 0.3%`],
    ['account', `${account} (identity ${values.deployer})`],
    ['first deposit', `${amount(xfn)} XFN and ${amount(xlm)} XLM`],
    ['opening price', `1 XFN = ${(Number(xlm) / Number(xfn)).toFixed(7)} XLM, and 1 XLM = ${(Number(xfn) / Number(xlm)).toFixed(7)} XFN`],
    ['it holds now', `${amount(held.xfn)} XFN and ${amount(held.xlm)} XLM`],
  ]);
  if (!values.broadcast) return console.log('\nNothing was sent. Add --broadcast to open the pool.');

  const entry = { id, address: poolAddress(id), account, deposits: [] };
  if (held.shares === null) {
    entry.trustlineTransaction = trustPool(options, values.deployer, issuer);
    console.log('\nTrustline to the pool\'s shares opened');
  }
  const opened = await eventually(() => poolOf(options, issuer), 'The pool');
  // The first deposit is taken whole, at exactly its own proportion.
  const made = await deposit(options, values.deployer, issuer, opened, xlm, xfn, price(xlm, xfn), price(xlm, xfn, true));
  entry.deposits.push({ transaction: made.transaction, xfn: String(made.xfn), xlm: String(made.xlm), shares: String(made.shares), time: new Date().toISOString() });
  record(options, 'pool', entry);
  console.log(`Deposited ${amount(made.xfn)} XFN and ${amount(made.xlm)} XLM\n\nReading it back from the network`);
  show([
    ['pool holds', `${amount(made.pool.xfn)} XFN and ${amount(made.pool.xlm)} XLM`],
    ['account\'s shares', `${amount(made.held.shares)} of ${amount(made.pool.shares)}`],
    ['account holds', `${amount(made.held.xfn)} XFN and ${amount(made.held.xlm)} XLM`],
  ]);
  if (made.xfn !== xfn || made.xlm !== xlm) refuse('The pool took other amounts than were offered. Look at it before adding more.');
  return console.log(`\nDone. Commit ${path.relative(process.cwd(), values.records)}. The pool is ${entry.address}.`);
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) {
  main(process.argv.slice(2)).catch((error) => {
    console.error(`\n${error instanceof DeployError || error.code?.startsWith('ERR_PARSE_ARGS') ? error.message : error.stack}`);
    process.exitCode = 1;
  });
}
