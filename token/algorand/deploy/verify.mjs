#!/usr/bin/env node
// Checks XFN on Algorand as it is on the network against this repository. Reads only, and needs no key.
//
//   node deploy/verify.mjs mainnet
//   node deploy/verify.mjs testnet --records deploy/deployments.json
//
// It takes the controller and the asset from the deployment records and asks the network for everything else: that
// the controller runs the committed program, that the asset is the one the controller made and nobody can change it,
// who administers, what circulates, and whether the controller has ALGO to spare. On mainnet it also fetches the
// published metadata. ALGOD_SERVER and ALGOD_TOKEN choose another node, so that no single node has to be believed.
import fs from 'node:fs';
import path from 'node:path';
import { parseArgs } from 'node:util';
import algosdk from 'algosdk';
import { BRIDGE, CONTROLLER } from '../src/xfn.mjs';
import { DeployError, NETWORKS, isOurs, programHash, reach, tokenChecks } from './deploy.mjs';
import { checkLive } from './metadata.mjs';

const UNIT = 1_000_000n;
const xfnOf = (units) => `${units / UNIT}${units % UNIT ? `.${String(units % UNIT).padStart(6, '0').replace(/0+$/, '')}` : ''} XFN`;
const refuse = (message) => { throw new DeployError(message); };

/** Returns the lines to show and whether everything is as it should be. */
export async function verify(networkName, records) {
  const network = NETWORKS[networkName];
  const { token, bridge } = JSON.parse(fs.readFileSync(records, 'utf8'))[networkName] ?? {};
  if (!token?.asset) refuse(`${records} has no token on ${networkName}`);
  const { algorand, genesisHash } = await reach(network);
  const [controller, asset] = [BigInt(token.controller), BigInt(token.asset)];
  const { checks, state, here } = await tokenChecks(algorand, { controller, asset, admin: token.admin });
  if (token.genesisHash) checks.push(['this is the network it was deployed to', token.genesisHash === genesisHash]);
  if (token.controllerProgram) checks.push(['the records name the committed program', token.controllerProgram === programHash(CONTROLLER)]);
  const account = await algorand.account.getInformation(here);
  const held = (await algorand.asset.getAccountInformation(here, asset)).balance;
  const circulating = 2_000_000_000n * UNIT - held;
  checks.push(['the genesis supply is minted', BigInt(state.pending_genesis) === 0n]);

  const none = algosdk.ALGORAND_ZERO_ADDRESS_STRING;
  let bridgeLine = 'none appointed: nobody can mint';
  if (state.bridge_minter !== none) {
    const appointed = BigInt(state.bridge_app);
    const { params } = await algorand.client.algod.getApplicationByID(appointed).do();
    checks.push(['the appointed bridge runs the committed program', await isOurs(algorand, appointed, BRIDGE)]);
    checks.push(['its programs are those that were appointed', BigInt(params.version ?? 0) === BigInt(state.bridge_version)]);
    if (bridge) checks.push(['it is the bridge in the records', BigInt(bridge.application) === appointed]);
    bridgeLine = `application ${appointed}, ${state.bridge_minter}`;
  }
  if (networkName === 'mainnet') {
    const problems = await checkLive(controller);
    checks.push([`the website serves its metadata and logo${problems.length ? `: ${problems.join('; ')}` : ''}`, !problems.length]);
  }
  const lines = [
    `XFN on ${networkName}: asset ${asset}, controller ${controller}`,
    ...checks.map(([label, passed]) => `  ${passed ? 'ok  ' : 'FAIL'} ${label}`),
    '',
    `  Administrator    ${state.admin}`,
    `  Pauser           ${state.pauser}`,
    `  Bridge           ${bridgeLine}`,
    `  Bridge mints     ${state.paused ? 'paused' : 'not paused'}, at most ${xfnOf(BigInt(state.max_bridge_mint))} each, fee ${Number(state.bridge_fee_bps) / 100}%`,
    `  Circulating      ${xfnOf(circulating)} of 2000000000`,
    `  Controller ALGO  ${Number(account.balance.microAlgo - account.minBalance.microAlgo) / 1e6} to spare above the ${Number(account.minBalance.microAlgo) / 1e6} it must hold`,
  ];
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
