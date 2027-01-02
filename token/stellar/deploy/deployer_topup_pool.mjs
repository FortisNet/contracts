#!/usr/bin/env node
// Adds XFN and XLM from the deployer's account to the liquidity pool that deployer_create_pool.mjs opened. See
// "Liquidity pools" in ../README.md.
//
//   node deploy/deployer_topup_pool.mjs mainnet --xfn 500               show the plan, send nothing
//   node deploy/deployer_topup_pool.mjs mainnet --xfn 500 --broadcast   add to the pool
//
// A pool takes both assets in the proportion it holds at that moment, which is its price: adding to it does not
// move the price. So only the XFN is named, and the script works out the XLM that goes with it. The pool's price
// can move between the plan and the deposit; --slippage, 0.5 unless told otherwise, is how many percent it may,
// and beyond that the network refuses the deposit and nothing is taken.
//
// It adds only to the pool in the record, from the account that opened it. The Stellar CLI signs with the identity
// --deployer, xfn-deployer unless told otherwise. Each deposit goes into deployments.json, which should be
// committed. Needs Node.js 22+ and the Stellar CLI 30+.
import fs from 'node:fs';
import path from 'node:path';
import { parseArgs } from 'node:util';
import { DeployError, NETWORKS, record, recorded, show } from './deploy.mjs';
import { addressOf, amount, deposit, holdings, mustAfford, poolOf, price, stroops } from './pool.mjs';

const refuse = (message) => { throw new DeployError(message); };

export async function main(argv) {
  const { values, positionals } = parseArgs({
    args: argv, allowPositionals: true, strict: true,
    options: {
      xfn: { type: 'string' }, slippage: { type: 'string', default: '0.5' }, deployer: { type: 'string', default: 'xfn-deployer' },
      records: { type: 'string', default: path.join(import.meta.dirname, 'deployments.json') }, broadcast: { type: 'boolean', default: false },
    },
  });
  const [networkName, ...rest] = positionals;
  if (!Object.hasOwn(NETWORKS, networkName ?? '') || rest.length) refuse('Usage: deployer_topup_pool.mjs <testnet|mainnet> --xfn <amount> [--slippage <percent>] [--broadcast]');
  if (!/^\d{1,2}(\.\d)?$/.test(values.slippage) || Number(values.slippage) > 10) refuse('--slippage is in percent, from 0 to 10, with at most one decimal');
  const options = { ...values, networkName, network: NETWORKS[networkName] };
  const xfn = stroops(values.xfn, 'xfn');
  const known = recorded(options);
  if (!known.pool) refuse('The record has no pool. Open it first with deployer_create_pool.mjs');
  const { issuer } = known.token;
  const account = addressOf(options, values.deployer);
  if (account !== known.pool.account) refuse(`The pool was opened by ${known.pool.account}, not by the account of ${values.deployer}`);
  const pool = await poolOf(options, issuer);
  if (!pool || pool.id !== known.pool.id) refuse('The pool in the record is not on this network');
  if (pool.xfn === 0n || pool.xlm === 0n) refuse('The pool is empty, so it has no price to add at. Open it again with deployer_create_pool.mjs after removing its record');
  const held = await holdings(options, account, issuer, pool.id);
  if (held.shares === null) refuse('The account has no trustline to the pool\'s shares');

  // The XLM that goes with the XFN at the pool's price, rounded up, and the most that may be taken if it moves.
  const tenths = BigInt(Math.round(Number(values.slippage) * 10));
  const xlm = (xfn * pool.xlm + pool.xfn - 1n) / pool.xfn;
  const most = xlm + (xlm * tenths + 999n) / 1000n;
  mustAfford(held, most, xfn, 0);
  console.log('Plan');
  show([
    ['network', networkName], ['pool', `${pool.address}, which holds ${amount(pool.xfn)} XFN and ${amount(pool.xlm)} XLM`],
    ['its price', `1 XFN = ${(Number(pool.xlm) / Number(pool.xfn)).toFixed(7)} XLM`],
    ['account', `${account} (identity ${values.deployer})`],
    ['to add', `${amount(xfn)} XFN and about ${amount(xlm)} XLM, at most ${amount(most)} XLM if the price moves up to ${values.slippage}%`],
    ['it holds now', `${amount(held.xfn)} XFN, ${amount(held.xlm)} XLM and ${amount(held.shares)} of the pool's ${amount(pool.shares)} shares`],
  ]);
  if (!values.broadcast) return console.log('\nNothing was sent. Add --broadcast to add to the pool.');

  const made = await deposit(options, values.deployer, issuer, pool, most, xfn,
    price(pool.xlm * (1000n - tenths), pool.xfn * 1000n), price(pool.xlm * (1000n + tenths), pool.xfn * 1000n, true));
  const entry = { ...known.pool, deposits: [...known.pool.deposits,
    { transaction: made.transaction, xfn: String(made.xfn), xlm: String(made.xlm), shares: String(made.shares), time: new Date().toISOString() }] };
  record(options, 'pool', entry);
  console.log(`\nDeposited ${amount(made.xfn)} XFN and ${amount(made.xlm)} XLM\n\nReading it back from the network`);
  show([
    ['pool holds', `${amount(made.pool.xfn)} XFN and ${amount(made.pool.xlm)} XLM`],
    ['account\'s shares', `${amount(made.held.shares)} of ${amount(made.pool.shares)}`],
    ['account holds', `${amount(made.held.xfn)} XFN and ${amount(made.held.xlm)} XLM`],
  ]);
  return console.log(`\nDone. Commit ${path.relative(process.cwd(), values.records)}.`);
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) {
  main(process.argv.slice(2)).catch((error) => {
    console.error(`\n${error instanceof DeployError || error.code?.startsWith('ERR_PARSE_ARGS') ? error.message : error.stack}`);
    process.exitCode = 1;
  });
}
