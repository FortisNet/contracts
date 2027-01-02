#!/usr/bin/env node
// Issues XFN on the XRP Ledger. See "Deploy" in ../README.md.
//
//   node deploy/deploy.mjs <testnet|mainnet> [--genesis 10000000] [--broadcast]
//
// Signs with the two accounts of deploy/.env, which deploy/wallet.mjs makes. Shows the plan and sends nothing unless
// given --broadcast. With it, each step looks at the ledger first and is skipped if it is done, and each transaction
// is written to deploy/deployments.json as soon as it is final. So a run that stopped is finished by running it
// again.
//
// What it does, in order:
//   1. Makes the issuer's settings: its domain, that holders can trade XFN and put it in escrow, and, for good,
//      that no holder can be frozen and no XFN taken back.
//   2. Opens the deployer's trust line and sends it the genesis supply.
//   3. Reads everything back from the ledger and checks it.
//
// Afterwards the issuer's key is still the one in deploy/.env, and whoever has it can create XFN. Keep it offline,
// and hand the issuer to its signers with deploy/handover.mjs when they exist.
import fs from 'node:fs';
import { parseArgs } from 'node:util';
import { dropsToXrp } from 'xrpl';
import { MAX_SUPPLY } from '../../protocol/protocol.mjs';
import { DOMAIN, issuerSettings, trustLine, xfn } from '../src/xfn.mjs';
import {
  RECORDS, UNIT, ask, confirm, connect, holding, networkOf, readRecords, record, refuse, report, run, soundness, state, submit,
  usage, whole,
} from './ledger.mjs';
import { needWallets } from './wallet.mjs';

/** XRP each account needs beyond its reserve: for its fees here, and for the issuer's signer list later. */
const SPARE_DROPS = 1_000_000n;
const SETTINGS = ['domain', 'trading', 'escrow', 'noFreeze'];

export function readOptions(argv) {
  const { values, positionals } = parseArgs({
    args: argv, allowPositionals: true, strict: true,
    options: {
      genesis: { type: 'string', default: '10000000' }, records: { type: 'string', default: RECORDS }, env: { type: 'string' },
      broadcast: { type: 'boolean', default: false }, help: { type: 'boolean', default: false },
    },
  });
  if (values.help) return { help: true };
  const [networkName, ...rest] = positionals;
  if (rest.length) refuse('Usage: deploy.mjs <testnet|mainnet> [--genesis <whole XFN>] [--broadcast]');
  const network = networkOf(networkName);
  if (!/^\d+$/.test(values.genesis) || BigInt(values.genesis) * UNIT > MAX_SUPPLY) refuse(`--genesis is in whole XFN, from 0 to ${MAX_SUPPLY / UNIT}`);
  return { ...values, networkName, network, genesisUnits: BigInt(values.genesis) * UNIT };
}

/** Which of the issuer's settings are made already, in the order of `issuerSettings`. */
const settingsDone = (info) => [
  (info.account_data.Domain ?? '').toUpperCase() === issuerSettings(info.account_data.Account)[0].Domain,
  info.account_flags.defaultRipple, info.account_flags.allowTrustLineLocking, info.account_flags.noFreeze,
];

/** The checks after a deployment: the ones that always hold, and that the genesis supply is all there is. */
export function inspect(s, deployerHolds, genesisUnits) {
  return [
    ...soundness(s),
    [`the supply is the genesis supply of ${whole(genesisUnits)} XFN, and the deployer holds it`,
      s.supply === genesisUnits && (deployerHolds?.units ?? 0n) === genesisUnits, `supply ${s.supply}, deployer ${deployerHolds?.units}`],
  ];
}

async function deploy(options, client) {
  const { network, networkName, genesisUnits } = options;
  const wallets = needWallets(options.env);
  const [issuer, deployer] = [wallets.issuer.classicAddress, wallets.deployer.classicAddress];
  let recorded = readRecords(options.records)[networkName];
  if (recorded && (recorded.issuer !== issuer || recorded.deployer !== deployer)) {
    refuse(`${options.records} says XFN on ${networkName} is issued by ${recorded.issuer}, which is not the issuer of the .env file`);
  }
  const { info: server } = (await client.request({ command: 'server_info' })).result;
  const reserve = { base: BigInt(Math.round(server.validated_ledger.reserve_base_xrp * 1e6)), each: BigInt(Math.round(server.validated_ledger.reserve_inc_xrp * 1e6)) };
  // The issuer will own a signer list; the deployer a trust line.
  const needs = { issuer: reserve.base + reserve.each + SPARE_DROPS, deployer: reserve.base + reserve.each + SPARE_DROPS };
  const accounts = {};
  for (const [role, address] of [['issuer', issuer], ['deployer', deployer]]) {
    accounts[role] = await ask(client, { command: 'account_info', account: address, signer_lists: true });
  }
  const funded = (role) => accounts[role] && BigInt(accounts[role].account_data.Balance) >= needs[role];

  console.log('Plan');
  for (const [name, value] of [
    ['network', `${networkName} (chain ${network.chainId})`],
    ['token', `XFN, issued by ${issuer}`],
    ['issuer', `${issuer}  ${accounts.issuer ? `${dropsToXrp(accounts.issuer.account_data.Balance)} XRP` : 'no account yet'}, needs ${dropsToXrp(String(needs.issuer))}`],
    ['deployer', `${deployer}  ${accounts.deployer ? `${dropsToXrp(accounts.deployer.account_data.Balance)} XRP` : 'no account yet'}, needs ${dropsToXrp(String(needs.deployer))}`],
    ['domain', DOMAIN],
    ['for good', 'no holder can be frozen, no XFN taken back'],
    ['genesis supply', `${whole(genesisUnits)} XFN, to the deployer`],
    ['afterwards', 'the issuer keeps its key until deploy/handover.mjs'],
  ]) console.log(`  ${name.padEnd(15)} ${value}`);
  if (!options.broadcast) return console.log('\nNothing was sent. Add --broadcast to deploy.');
  if (!funded('issuer') || !funded('deployer')) {
    return console.log(`\nSend XRP first, then run this again:\n${['issuer', 'deployer'].filter((role) => !funded(role))
      .map((role) => `  at least ${dropsToXrp(String(needs[role]))} XRP to the ${role}, ${wallets[role].classicAddress}`).join('\n')}`);
  }
  await confirm(networkName, 'This issues XFN on the public network, and gives up freezing for good.', 'mainnet');

  if (!recorded?.since) {
    // A new account's sequence number is the ledger it was made in, until it sends something.
    const { account_data: data, signer_lists: lists } = accounts.issuer;
    const { transactions } = (await client.request({ command: 'account_tx', account: issuer, forward: true, limit: 50 })).result;
    if (data.OwnerCount !== 0 || data.RegularKey || lists?.length || transactions.some(({ tx_json: tx }) => tx.Account === issuer)
      || transactions[0]?.ledger_index !== data.Sequence) {
      refuse('The issuer account has been used before. XFN needs an account that has done nothing: make a new one');
    }
    recorded = record(options.records, networkName, { chainId: String(network.chainId), currency: 'XFN', issuer, deployer, since: data.Sequence, domain: DOMAIN });
  }
  const send = async (name, transaction, wallet) => {
    const result = await submit(client, network, transaction, wallet);
    console.log(`  sent ${name.padEnd(10)} ${result.hash}`);
    recorded = record(options.records, networkName, { transactions: { [name]: result.hash } });
  };
  console.log('');
  const done = settingsDone(accounts.issuer);
  for (const [index, transaction] of issuerSettings(issuer).entries()) {
    if (!done[index]) await send(SETTINGS[index], transaction, wallets.issuer);
  }
  // The settings have to be right before any XFN exists: a trust line made earlier would not allow trading.
  report(soundness(await state(client, issuer)));
  if (!await holding(client, issuer, deployer)) await send('trustLine', trustLine(deployer, issuer), wallets.deployer);
  if (!recorded.transactions?.genesis && genesisUnits > 0n) {
    const { supply } = await state(client, issuer);
    if (supply !== 0n) refuse(`XFN exists already (${supply} units) and this record has no genesis payment. Do not use this issuer`);
    await send('genesis', { TransactionType: 'Payment', Account: issuer, Destination: deployer, Amount: xfn(issuer, genesisUnits) }, wallets.issuer);
  }

  console.log('\nReading it back from the ledger');
  const final = await state(client, issuer);
  report(inspect(final, await holding(client, issuer, deployer), genesisUnits));
  record(options.records, networkName, { genesisSupply: String(genesisUnits), checkedInLedger: final.ledger });
  const next = [
    'Commit deploy/deployments.json',
    ...(networkName === 'mainnet' ? ['Write the domain file and put it online: node deploy/metadata.mjs mainnet --write'] : []),
    `Check it all without any key: node deploy/verify.mjs ${networkName}`,
    `Keep deploy/.env offline. When the signers exist: node deploy/handover.mjs ${networkName} --help`,
  ];
  return console.log(`\nDone. XFN is the currency XFN issued by ${issuer}. Next:\n${next.map((step, i) => `  ${i + 1}. ${step}`).join('\n')}`);
}

export async function main(argv) {
  const options = readOptions(argv);
  if (options.help) return console.log(usage(import.meta.filename));
  const client = await connect(options.networkName);
  try { return await deploy(options, client); } finally { await client.disconnect(); }
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) run(main);
