#!/usr/bin/env node
'use strict';

/**
 * Deploy FortisNetToken to Ethereum, Base, BNB Smart Chain, Robinhood Chain and Avalanche C-Chain,
 * minting 100,000,000 XFN to the administrator on each, and verify the source on every explorer.
 *
 * This is a fixed configuration of deploy.js, which does the work. Nothing is broadcast until all of
 * these pass, in this order, for every chain:
 *
 *   1. Configuration: deployer key, XFN_SALT and XFN_ADMIN are set.
 *   2. Preflight per chain: the RPC is the right chain, the CREATE2 factory exists, the token is not
 *      already there, and the deployer holds enough native currency to pay for the deployment.
 *   3. Explorers: ETHERSCAN_API_KEY is set, has API credits left, and is accepted for Ethereum, Base
 *      and BNB. Base and BNB need a paid Etherscan plan: a free-plan key is detected and stops the
 *      run. The free verifiers must answer too: Routescan for Avalanche (Snowtrace) and Sourcify for
 *      Robinhood Chain (shown on its Blockscout explorer).
 *   4. Confirmation (unless --yes).
 *
 * Then it deploys chain by chain, verifying each contract as it lands. Every chain uses the same
 * salt, admin and supply, so the token has the same address on all five. Re-running is safe: chains
 * that already have the token are skipped.
 *
 * Supply: each chain mints its own 100M, so the five chains hold 500M in total. Tokens bridged between
 * them are burned on one side and minted on the other, so that total only changes through this
 * deployment.
 *
 * Usage:
 *   node deploy/deploy-all.js --dry-run     checks and simulation only, nothing is broadcast
 *   node deploy/deploy-all.js               deploy to the five mainnets
 *   node deploy/deploy-all.js testnet       rehearse on their testnets first
 *
 * Other options (--yes, --env-file PATH, --resume, --keep-going, --allow-second-token) are passed
 * through to deploy.js. The testnets already hold an older test token, so a testnet rehearsal needs
 * --allow-second-token.
 */

const { spawnSync } = require('./security');
const path = require('node:path');

const CHAINS = ['ethereum', 'base', 'bnb', 'robinhood', 'avalanche'];
const SUPPLY_PER_CHAIN = '100000000'; // whole XFN
const PASS_THROUGH = new Set([
  '--dry-run',
  '--simulate',
  '--yes',
  '-y',
  '--resume',
  '--keep-going',
  '--allow-second-token',
  '--help',
  '-h',
]);

const args = process.argv.slice(2);
const forwarded = [];
let network = 'mainnet';

for (let i = 0; i < args.length; i++) {
  const arg = args[i];
  if (arg === 'testnet' || arg === '--testnet') network = 'testnet';
  else if (arg === 'mainnet' || arg === '--mainnet') network = 'mainnet';
  else if (arg === '--env-file') {
    if (!args[i + 1]) {
      console.error('Missing configuration file path.');
      process.exit(2);
    }
    forwarded.push(arg, args[++i]);
  }
  else if (PASS_THROUGH.has(arg)) forwarded.push(arg);
  else {
    console.error(`deploy-all: unknown argument. The chains and supply are fixed; see the header of this file.`);
    process.exit(2);
  }
}

if (process.env.XFN_INITIAL_SUPPLY && process.env.XFN_INITIAL_SUPPLY.replace(/_/g, '') !== SUPPLY_PER_CHAIN) {
  console.log(`deploy-all: ignoring the supplied XFN_INITIAL_SUPPLY; this script mints ${SUPPLY_PER_CHAIN} per chain.`);
}

const result = spawnSync(
  process.execPath,
  [
    path.join(__dirname, 'deploy.js'),
    ...CHAINS,
    network,
    '--genesis-each-chain',
    '--require-verify',
    ...forwarded,
  ],
  {
    stdio: 'inherit',
    env: { XFN_INITIAL_SUPPLY: SUPPLY_PER_CHAIN },
  },
);

process.exit(result.status ?? 1);
