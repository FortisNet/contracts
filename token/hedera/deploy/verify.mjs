#!/usr/bin/env node
// Checks XFN on Hedera as it is on the network against this repository. Reads only, and needs no key.
//
//   node deploy/verify.mjs mainnet
//   node deploy/verify.mjs testnet --records deploy/deployments.json
//
// It takes the controller from the deployment records and asks the network for everything else: that the controller
// runs this build's code and nobody holds a key to it, that the token is the one it made and nobody can change it
// or charge a fee on its transfers, who administers, which bridge may mint, how much XFN there is, and for how long
// the controller's HBAR pays for renewals. On mainnet it also fetches the published metadata. HEDERA_RPC_URL and
// HEDERA_MIRROR_URL choose other endpoints.
import fs from 'node:fs';
import path from 'node:path';
import { parseArgs } from 'node:util';
import { DeployError, NETWORKS, hbar, inspect, readRecords, rpc, view } from './deploy.mjs';
import { checkLive } from './metadata.mjs';
import { WARN_YEARS, exchangeRate, inYears, yearsCovered } from './renewal.mjs';

const UNIT = 1_000_000n;
const ZERO = `0x${'0'.repeat(40)}`;
const refuse = (message) => { throw new DeployError(message); };

/** Returns the lines to show and whether everything is as it should be. */
export async function verify(networkName, records) {
  const network = NETWORKS[networkName];
  const entry = readRecords(records)[networkName]?.controller;
  if (!entry?.address) refuse(`${records} has no controller on ${networkName}`);
  const chainId = Number(await rpc(network, 'eth_chainId'));
  if (chainId !== network.chainId) refuse(`The RPC endpoint is chain ${chainId}, not ${networkName} (${network.chainId})`);

  const options = { kind: 'controller', networkName, network, admin: entry.admin, genesisUnits: BigInt(entry.genesisSupply ?? 0) };
  const read = (signature, ...args) => view(network, entry.address, signature, ...args)[0];
  const { checks, details } = await inspect(options, {}, entry.address);
  if (!details) return { lines: checks.map(([label, passed]) => `  ${passed ? 'ok  ' : 'FAIL'} ${label}`), ok: false };
  // The administrator may have been handed over since; the record says who it was at deployment.
  const admin = read('defaultAdmin()(address)');
  const known = checks.findIndex(([label]) => label === 'administrator is the intended one');
  checks[known] = ['the administrator is the one in the records, or a later one', admin !== ZERO];
  if (entry.token) checks.push(['the token is the one in the records', String(details.token).toLowerCase() === entry.token.toLowerCase()]);
  if (networkName === 'mainnet') {
    const problems = await checkLive();
    checks.push([`the website serves the metadata and logo${problems.length ? `: ${problems.join('; ')}` : ''}`, !problems.length]);
  }
  const minter = read('getBridgeMinter()(address)');
  const supply = BigInt(read('pendingGenesisSupply()(uint256)')) === 0n ? 'minted' : 'not minted yet';
  const total = BigInt(view(network, details.token, 'totalSupply()(uint256)')[0].split(' ')[0]);
  const balance = BigInt(await rpc(network, 'eth_getBalance', [entry.address, 'latest']));
  const years = yearsCovered(balance, await exchangeRate(network));
  const lines = [
    `XFN on ${networkName}: token ${details.tokenId} (${details.token}), controller ${details.contractId} (${entry.address})`,
    ...checks.map(([label, passed]) => `  ${passed ? 'ok  ' : 'FAIL'} ${label}`),
    '',
    `  Administrator     ${admin}${admin.toLowerCase() === String(entry.admin).toLowerCase() ? '' : ' (handed over since deployment)'}`,
    `  Bridge            ${minter === ZERO ? 'none appointed: nobody can mint' : minter}`,
    `  Bridge mints      ${read('isBridgePaused()(bool)') === 'true' || read('isBridgePaused()(bool)') === true ? 'paused' : 'not paused'}, fee ${Number(read('getBridgeFee()(uint256)').split(' ')[0]) / 100}%`,
    `  Genesis supply    ${supply}`,
    `  In existence      ${total / UNIT} XFN of 2000000000`,
    `  Controller HBAR   ${hbar(balance)}, ${inYears(years)} of renewals at today's price`,
  ];
  // Not a failure: Hedera does not collect renewals today, and the token is what the repository describes.
  if (years < WARN_YEARS) {
    lines.push('', `  WARNING  The controller holds under ${WARN_YEARS} years of renewals. Add HBAR with: node deploy/renewal.mjs ${networkName}`);
  }
  return { lines, ok: checks.every(([, passed]) => passed) };
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) {
  try {
    const { values, positionals } = parseArgs({
      allowPositionals: true, strict: true, options: { records: { type: 'string', default: path.join(import.meta.dirname, 'deployments.json') } },
    });
    if (positionals.length !== 1 || !Object.hasOwn(NETWORKS, positionals[0])) refuse('Usage: verify.mjs <testnet|mainnet> [--records FILE]');
    const { lines, ok } = await verify(positionals[0], values.records);
    console.log(lines.join('\n'));
    if (!ok) {
      console.error('\nThis is not what the repository describes.');
      process.exitCode = 1;
    }
  } catch (error) {
    console.error(error instanceof DeployError ? `Stopped: ${error.message}` : error);
    process.exitCode = 1;
  }
}
