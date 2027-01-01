#!/usr/bin/env node
// Gives XFN's controller on Hedera the HBAR that pays for renewals. See "Renewal" in ../README.md.
//
//   node deploy/renewal.mjs testnet                 show what the controller holds and what 20 years need
//   node deploy/renewal.mjs testnet --broadcast     send the difference from the account of deploy/.env
//   node deploy/renewal.mjs mainnet --years 30      plan for another number of years
//
// Hedera means to charge rent for keeping a token and a contract, every 90 days, from the account the token names:
// the controller. The controller holds no HBAR after deployment. Only the token's admin key, while there is one,
// could name another payer. Hedera does not collect this rent today. This script puts HBAR there ahead of time, so that the first
// years are paid whenever collection starts.
//
// It sends only what is missing, so running it again sends nothing. The transfer is a native Hedera transfer,
// because the controller has no `receive` function and refuses HBAR sent as an EVM call. The recovery role can
// take the HBAR out again with `recoverHbar`.
import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline/promises';
import { parseArgs } from 'node:util';
import * as H from '@hiero-ledger/sdk';
import { DeployError, NETWORKS, hbar, mirror, readRecords, rpc } from './deploy.mjs';
import { readWallet } from './wallet.mjs';

/** Hedera's published rent for a contract, in US cents for 90 days. */
const CONTRACT_CENTS = 2.6;
/** Hedera has published no rent for a token. This assumes the same as for a contract. */
const TOKEN_CENTS = 2.6;
const PERIOD_DAYS = 90;
const CENTS_A_YEAR = ((CONTRACT_CENTS + TOKEN_CENTS) * 365) / PERIOD_DAYS;
/** The assumption every figure here rests on, for the reports. */
export const ASSUMPTION = `${CONTRACT_CENTS} US cents per ${PERIOD_DAYS} days each for the contract and the token`;
/** What this script fills the controller up to. */
export const TARGET_YEARS = 20;
/** Below this, verify.mjs warns. */
export const WARN_YEARS = 5;

const WEIBAR = 10n ** 18n; // The JSON-RPC relay counts HBAR with 18 decimals.
const refuse = (message) => { throw new DeployError(message); };

const centsPerHbar = ({ cent_equivalent: cents, hbar_equivalent: hbars }) => {
  if (!(cents > 0 && hbars > 0)) refuse('The mirror node returned no usable HBAR exchange rate');
  return cents / hbars;
};

/** Whole HBAR that pay for `years` of renewals at this exchange rate. */
export const renewalHbar = (years, rate) => Math.ceil((years * CENTS_A_YEAR) / centsPerHbar(rate));

/** Years of renewals that a balance pays for at this exchange rate. The balance is in the relay's 18 decimals. */
export const yearsCovered = (balance, rate) => (Number(balance / 10n ** 14n) / 10_000) * centsPerHbar(rate) / CENTS_A_YEAR;

/** "about 12 years", for the reports. */
export const inYears = (years) => (years < 1 ? 'less than a year' : `about ${Math.floor(years)} year${Math.floor(years) === 1 ? '' : 's'}`);

/** The exchange rate the network charges its fees at. */
export const exchangeRate = async (network) => (await mirror(network, 'network/exchangerate'))?.current_rate;

/**
 * Sends HBAR from one account to another with a native transfer, signed and paid by the client's operator.
 * Returns the transaction's ID and its status.
 */
export async function sendHbar(client, from, to, hbars) {
  const amount = new H.Hbar(hbars);
  const response = await new H.TransferTransaction().addHbarTransfer(from, amount.negated()).addHbarTransfer(to, amount)
    .setTransactionMemo('XFN renewal').execute(client);
  const receipt = await response.getReceipt(client);
  return { id: response.transactionId.toString(), status: receipt.status.toString() };
}

/** What the controller holds and what it lacks. Reads only. */
export async function plan(networkName, records, years) {
  const network = NETWORKS[networkName];
  const address = readRecords(records)[networkName]?.controller?.address;
  if (!address) refuse(`${records} has no controller on ${networkName}`);
  const chainId = Number(await rpc(network, 'eth_chainId'));
  if (chainId !== network.chainId) refuse(`The RPC endpoint is chain ${chainId}, not ${networkName} (${network.chainId})`);
  const contractId = (await mirror(network, `contracts/${address}`))?.contract_id;
  if (!contractId) refuse(`${address} is not a contract on ${networkName}`);
  const rate = await exchangeRate(network);
  const balance = BigInt(await rpc(network, 'eth_getBalance', [address, 'latest']));
  const target = renewalHbar(years, rate);
  const missing = BigInt(target) * WEIBAR - balance;
  // Whole HBAR, rounded up.
  const send = missing > 0n ? Number((missing + WEIBAR - 1n) / WEIBAR) : 0;
  return { network, networkName, address, contractId, rate, balance, years, target, send };
}

const describe = (p) => [
  `XFN's controller on ${p.networkName}: ${p.contractId} (${p.address})`,
  `  Holds             ${hbar(p.balance)} HBAR, ${inYears(yearsCovered(p.balance, p.rate))} of renewals by estimate`,
  `  ${String(p.years).padEnd(3)} years need    ${p.target} HBAR, at ${(p.rate.cent_equivalent / p.rate.hbar_equivalent).toFixed(2)} cents for 1 HBAR`,
  `  To send           ${p.send ? `${p.send} HBAR` : 'nothing: it holds enough'}`,
  '',
  `  An estimate, not a term that is paid for. It assumes ${ASSUMPTION}:`,
  '  Hedera\'s published price for a contract, and none is published for a token. Hedera collects neither today,',
  '  and may price them differently or charge for storage when it starts. The HBAR needed moves with its price.',
];

async function confirmMainnet(p) {
  if (p.networkName !== 'mainnet') return;
  if (!process.stdin.isTTY) refuse('A mainnet transfer has to be confirmed in a terminal');
  const terminal = readline.createInterface({ input: process.stdin, output: process.stdout });
  const answer = await terminal.question(`\nType mainnet to send ${p.send} HBAR to the controller: `);
  terminal.close();
  if (answer.trim() !== 'mainnet') refuse('Not confirmed; nothing was sent');
}

async function broadcast(p) {
  if (p.networkName === 'local') refuse('A native transfer needs testnet or mainnet');
  const wallet = readWallet(process.env.XFN_DEPLOY_ENV || undefined);
  if (!wallet) refuse('There is no deploy/.env to pay from. Make it with: node deploy/wallet.mjs');
  const payer = (await mirror(p.network, `accounts/${wallet.address}`))?.account;
  if (!payer) refuse(`${wallet.address} has no account on ${p.networkName} yet. Send it HBAR first.`);
  const held = BigInt(await rpc(p.network, 'eth_getBalance', [wallet.address, 'latest']));
  // One HBAR more than the amount, for the fee and so that the account is not emptied.
  if (held < BigInt(p.send + 1) * WEIBAR) refuse(`${payer} (${wallet.address}) needs ${p.send + 1} HBAR and has ${hbar(held)}`);
  await confirmMainnet(p);
  const client = H.Client.forName(p.networkName).setOperator(payer, H.PrivateKey.fromStringECDSA(wallet.key));
  try {
    const sent = await sendHbar(client, payer, p.contractId, p.send);
    if (sent.status !== 'SUCCESS') refuse(`The transfer ${sent.id} ended as ${sent.status}`);
    return { ...sent, payer };
  } finally {
    client.close();
  }
}

export async function main(argv) {
  const { values, positionals } = parseArgs({
    args: argv, allowPositionals: true, strict: true,
    options: {
      broadcast: { type: 'boolean', default: false },
      years: { type: 'string', default: String(TARGET_YEARS) },
      records: { type: 'string', default: path.join(import.meta.dirname, 'deployments.json') },
    },
  });
  if (positionals.length !== 1 || !Object.hasOwn(NETWORKS, positionals[0])) {
    refuse('Usage: renewal.mjs <testnet|mainnet> [--years N] [--broadcast] [--records FILE]');
  }
  if (!/^[1-9]\d{0,2}$/.test(values.years)) refuse('--years takes a whole number from 1 to 999');
  const p = await plan(positionals[0], values.records, Number(values.years));
  console.log(describe(p).join('\n'));
  if (!p.send) return;
  if (!values.broadcast) {
    console.log('\nNothing was sent. Add --broadcast to send it from the account of deploy/.env.');
    return;
  }
  const sent = await broadcast(p);
  console.log(`\nSent ${p.send} HBAR from ${sent.payer} in transaction ${sent.id}.`);
  // The relay and the mirror node run a few seconds behind consensus.
  let balance = p.balance;
  for (let attempt = 0; attempt < 30 && balance === p.balance; attempt++) {
    await new Promise((resolve) => { setTimeout(resolve, 2_000); });
    balance = BigInt(await rpc(p.network, 'eth_getBalance', [p.address, 'latest']));
  }
  if (balance === p.balance) refuse('The controller\'s balance has not changed after a minute. Look the transaction up before sending again.');
  console.log(`The controller holds ${hbar(balance)} HBAR now, ${inYears(yearsCovered(balance, p.rate))} of renewals by estimate.`);
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) {
  try {
    await main(process.argv.slice(2));
  } catch (error) {
    console.error(error instanceof DeployError ? `Stopped: ${error.message}` : error);
    process.exitCode = 1;
  }
}
