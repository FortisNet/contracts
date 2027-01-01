#!/usr/bin/env node
// Checks XFN on Hedera as it is on the network against this repository. Reads only, and needs no key.
//
//   node deploy/verify.mjs mainnet
//   node deploy/verify.mjs mainnet --admin 0x... --bridge 0x...   also check who governs and which bridge mints
//   node deploy/verify.mjs mainnet --bridge none --json           for a monitor
//
// It takes the controller from the deployment records and asks the network for everything else. It is meant
// for any day of the token's life, not only the day it was deployed, so it keeps two things apart:
//
//   What can never change, and is checked: the controller's code, that nobody holds a key to it, the token's
//   name, cap, keys, memo and fees, who the genesis supply went to, and that no more XFN exists than the cap.
//   On mainnet also that the website serves the metadata.
//
//   What governance may change, and is shown: the administrator, the bridge, the pause, the fee and its
//   treasury, the mint limit, the supply, and the HBAR that pays for renewals. These are not judged, because
//   a bridge, a fee or a new administrator is ordinary operation. Give --admin or --bridge to have them
//   compared with what you expect.
//
// HEDERA_RPC_URL and HEDERA_MIRROR_URL choose other endpoints.
import fs from 'node:fs';
import path from 'node:path';
import { parseArgs } from 'node:util';
import {
  DeployError, NETWORKS, artifactOf, hasNoOutsideKey, hbar, inspectToken, mirror, readRecords, rpc, sameCode, view,
} from './deploy.mjs';
import { checkLive } from './metadata.mjs';
import { ASSUMPTION, WARN_YEARS, exchangeRate, inYears, yearsCovered } from './renewal.mjs';

const UNIT = 1_000_000n;
const CAP = 2_000_000_000n * UNIT;
const MAX_FEE = 200n; // hundredths of a percent
const ZERO = `0x${'0'.repeat(40)}`;
const refuse = (message) => { throw new DeployError(message); };
const same = (a, b) => String(a).toLowerCase() === String(b).toLowerCase();
// cast prints large numbers as "1000000 [1e6]".
const number = (value) => BigInt(String(value).split(' ')[0]);
const day = (seconds) => new Date(Number(seconds) * 1000).toISOString().slice(0, 10);

/**
 * Returns what to show, whether everything permanent is as it should be, and the same as data.
 * `expected.admin` and `expected.bridge` (an address, or "none") are compared with the current ones if given.
 */
export async function verify(networkName, records, expected = {}) {
  const network = NETWORKS[networkName];
  const entry = readRecords(records)[networkName]?.controller;
  if (!entry?.address) refuse(`${records} has no controller on ${networkName}`);
  const chainId = Number(await rpc(network, 'eth_chainId'));
  if (chainId !== network.chainId) refuse(`The RPC endpoint is chain ${chainId}, not ${networkName} (${network.chainId})`);

  const code = await rpc(network, 'eth_getCode', [entry.address, 'latest']);
  const checks = [['code is exactly this build', code.length > 2 && sameCode(code, artifactOf('FortisNetTokenController'))]];
  const line = ([label, passed]) => `  ${passed ? 'ok  ' : 'FAIL'} ${label}`;
  // Calling a different contract below would only produce confusing errors.
  if (!checks[0][1]) return { lines: checks.map(line), ok: false, data: { network: networkName, ok: false } };

  const read = (signature, ...args) => view(network, entry.address, signature, ...args)[0];
  const { token, tokenId, entity, contract, checks: permanent } = await inspectToken(network, entry.address);
  const genesis = BigInt(entry.genesisSupply ?? 0);
  const pending = number(read('pendingGenesisSupply()(uint256)'));
  const total = BigInt(entity.total_supply);
  const fee = number(read('getBridgeFee()(uint256)'));
  const admin = read('defaultAdmin()(address)');
  const minter = read('getBridgeMinter()(address)');
  checks.push(
    ['nobody holds a key to the controller', hasNoOutsideKey(contract)],
    ...permanent,
    ['the controller pays for the token\'s renewal', entity.auto_renew_account === contract.contract_id],
    ...(entry.token ? [['the token is the one in the records', same(token, entry.token)]] : []),
    ['the genesis supply goes to the account in the records', same(read('genesisRecipient()(address)'), entry.admin)],
    // It is minted once, whole, or not yet. What exists later also depends on bridges and burns.
    [pending === 0n ? 'the genesis supply was minted' : 'the genesis supply is the recorded amount, not minted yet',
      pending === 0n || pending === genesis],
    ['no more XFN exists than the cap', total <= CAP],
    ['the bridge fee is within its limit of 2%', fee <= MAX_FEE],
  );
  if (networkName === 'mainnet') {
    const problems = await checkLive();
    checks.push([`the website serves the metadata and logo${problems.length ? `: ${problems.join('; ')}` : ''}`, !problems.length]);
  }
  if (expected.admin) checks.push([`the administrator is ${expected.admin}`, same(admin, expected.admin)]);
  if (expected.bridge) {
    const none = expected.bridge === 'none';
    checks.push([none ? 'no bridge can mint' : `the bridge is ${expected.bridge}`, same(minter, none ? ZERO : expected.bridge)]);
  }

  const paused = String(read('isBridgePaused()(bool)')) === 'true';
  const treasury = read('getTreasury()(address)');
  const limit = number(read('getMaxBridgeMintAmount()(uint256)'));
  const [nextAdmin] = view(network, entry.address, 'pendingDefaultAdmin()(address,uint48)');
  const balance = BigInt(await rpc(network, 'eth_getBalance', [entry.address, 'latest']));
  const years = yearsCovered(balance, await exchangeRate(network));
  // The mirror node gives a token's expiry in nanoseconds and a contract's in seconds.
  const tokenExpiry = entity.expiry_timestamp ? BigInt(entity.expiry_timestamp) / 1_000_000_000n : null;
  const contractExpiry = contract.expiration_timestamp ? BigInt(String(contract.expiration_timestamp).split('.')[0]) : null;

  const lines = [
    `XFN on ${networkName}: token ${tokenId} (${token}), controller ${contract.contract_id} (${entry.address})`,
    '',
    'What can never change',
    ...checks.map(line),
    '',
    'What governance may change, as it is now',
    `  Administrator     ${admin}${same(admin, entry.admin) ? ', as at deployment' : ', handed over since deployment'}`,
    ...(same(nextAdmin, ZERO) ? [] : [`  Handover begun    to ${nextAdmin}`]),
    `  Bridge            ${same(minter, ZERO) ? 'none appointed: nobody can mint' : minter}`,
    `  Bridge mints      ${paused ? 'paused' : 'not paused'}, at most ${limit / UNIT} XFN in one mint`,
    `  Bridge fee        ${Number(fee) / 100}%${same(treasury, ZERO) ? ', no fee treasury' : `, paid to ${treasury}`}`,
    `  Genesis supply    ${genesis / UNIT} XFN, ${pending === 0n ? 'minted' : 'not minted yet'}`,
    `  In existence      ${total / UNIT} XFN of 2000000000`,
    `  Controller HBAR   ${hbar(balance)}, ${inYears(years)} of renewals by estimate (${ASSUMPTION})`,
    // Hedera does not enforce expiry today, so a date that has passed is no fault.
    ...(tokenExpiry ? [`  Token expires     ${day(tokenExpiry)}${tokenExpiry * 1000n < BigInt(Date.now())
      ? ', which has passed: Hedera does not collect renewals yet' : ', and is then renewed from the controller\'s HBAR'}`] : []),
    ...(contractExpiry ? [`  Controller expires ${day(contractExpiry)}`] : []),
  ];
  // Not a failure: Hedera does not collect renewals today, and the token is what the repository describes.
  const warnings = years < WARN_YEARS
    ? [`The controller holds under ${WARN_YEARS} years of renewals by estimate. Add HBAR with: node deploy/renewal.mjs ${networkName}`] : [];
  for (const warning of warnings) lines.push('', `  WARNING  ${warning}`);
  const ok = checks.every(([, passed]) => passed);
  const data = {
    network: networkName, ok, controller: entry.address, controllerId: contract.contract_id, token, tokenId,
    checks: checks.map(([label, passed]) => ({ label, passed })),
    state: {
      administrator: admin, administratorAtDeployment: entry.admin, pendingAdministrator: same(nextAdmin, ZERO) ? null : nextAdmin,
      bridge: same(minter, ZERO) ? null : minter, bridgePaused: paused, bridgeFeeBps: Number(fee),
      feeTreasury: same(treasury, ZERO) ? null : treasury, maxBridgeMint: String(limit), genesisSupply: String(genesis),
      genesisMinted: pending === 0n, totalSupply: String(total), controllerTinybars: String(balance / 10n ** 10n),
      renewalYearsEstimated: Math.floor(years), tokenExpiry: tokenExpiry ? Number(tokenExpiry) : null,
      controllerExpiry: contractExpiry ? Number(contractExpiry) : null,
    },
    warnings,
  };
  return { lines, ok, data };
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) {
  try {
    const { values, positionals } = parseArgs({
      allowPositionals: true,
      strict: true,
      options: {
        records: { type: 'string', default: path.join(import.meta.dirname, 'deployments.json') },
        admin: { type: 'string' },
        bridge: { type: 'string' },
        json: { type: 'boolean', default: false },
      },
    });
    if (positionals.length !== 1 || !Object.hasOwn(NETWORKS, positionals[0])) {
      refuse('Usage: verify.mjs <testnet|mainnet> [--admin ADDRESS] [--bridge ADDRESS|none] [--json] [--records FILE]');
    }
    const address = /^0x[0-9a-fA-F]{40}$/;
    if (values.admin && !address.test(values.admin)) refuse('--admin takes an EVM address');
    if (values.bridge && values.bridge !== 'none' && !address.test(values.bridge)) refuse('--bridge takes an EVM address or "none"');
    const { lines, ok, data } = await verify(positionals[0], values.records, values);
    console.log(values.json ? JSON.stringify(data, null, 2) : lines.join('\n'));
    if (!ok) {
      if (!values.json) console.error('\nThis is not what the repository describes.');
      process.exitCode = 1;
    }
  } catch (error) {
    console.error(error instanceof DeployError ? `Stopped: ${error.message}` : error);
    process.exitCode = 1;
  }
}
