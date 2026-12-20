#!/usr/bin/env node
'use strict';

/**
 * Switch the deployer's HyperEVM transactions to big blocks (or back), and report the current setting.
 *
 * HyperEVM has small 1-second blocks (~2-3M gas) and big 1-minute blocks (30M gas). Every address is on
 * small blocks by default, and a FortisNetToken deployment (~6.5M gas) only fits in a big one: sent from
 * an address on small blocks it is accepted and never included. This helper flips the setting with the
 * HyperCore action `{"type": "evmUserModify", "usingBigBlocks": true}`, signed by the encrypted account named in
 * deploy/.env. It is not an EVM transaction and costs no gas.
 *
 * The signing follows Hyperliquid's official SDK (`Exchange.use_big_blocks`): the action is
 * msgpack-encoded, hashed with the nonce, and signed as an EIP-712 "phantom agent" in the
 * `Exchange` domain (chainId 1337). Hashing and signing go through `cast`, like the other deploy scripts,
 * so this file has no dependencies.
 *
 * Usage:
 *   node deploy/hyperliquid-big-blocks.js status          show the deployer's current setting
 *   node deploy/hyperliquid-big-blocks.js on              opt into big blocks (asks to confirm)
 *   node deploy/hyperliquid-big-blocks.js off             back to small blocks after deploying
 *   options: testnet | --yes | --env-file PATH
 *
 * Requirement: the address must already exist on HyperCore (have received funds there); Hyperliquid
 * rejects actions from unknown addresses. The helper checks this first.
 */

const { accountName, loadEnvFile, redact, spawnSync } = require('./security');
const path = require('node:path');
const readline = require('node:readline/promises');

const { CHAINS, rpcUrlFor } = require('./chains');

const API = {
  mainnet: 'https://api.hyperliquid.xyz',
  testnet: 'https://api.hyperliquid-testnet.xyz',
};

class HelperError extends Error {}

// ---------------------------------------------------------------------------
// Signing (mirrors hyperliquid-python-sdk: action_hash, construct_phantom_agent, l1_payload)
// ---------------------------------------------------------------------------

/** Minimal msgpack for the action's shape: a map of short strings and booleans. */
function msgpack(value) {
  if (typeof value === 'boolean') return Buffer.from([value ? 0xc3 : 0xc2]);
  if (typeof value === 'string') {
    const bytes = Buffer.from(value, 'utf8');
    if (bytes.length < 32) return Buffer.concat([Buffer.from([0xa0 | bytes.length]), bytes]);
    if (bytes.length < 256) return Buffer.concat([Buffer.from([0xd9, bytes.length]), bytes]);
    throw new HelperError('string too long for this encoder');
  }
  if (value && typeof value === 'object') {
    const entries = Object.entries(value);
    if (entries.length >= 16) throw new HelperError('map too large for this encoder');
    return Buffer.concat([
      Buffer.from([0x80 | entries.length]),
      ...entries.flatMap(([key, entry]) => [msgpack(key), msgpack(entry)]),
    ]);
  }
  throw new HelperError(`cannot encode ${typeof value}`);
}

function cast(args) {
  const result = spawnSync('cast', args, { encoding: 'utf8' });
  if (result.error) throw new HelperError(`could not run cast: ${result.error.message}`);
  if (result.status !== 0) throw new HelperError((result.stderr || result.stdout).trim());
  return result.stdout.trim();
}

/** The action hash: keccak256(msgpack(action) ++ nonce as 8 bytes ++ 0x00 for "no vault"). */
function actionHash(action, nonce) {
  const nonceBytes = Buffer.alloc(8);
  nonceBytes.writeBigUInt64BE(BigInt(nonce));
  const data = Buffer.concat([msgpack(action), nonceBytes, Buffer.from([0x00])]);
  return cast(['keccak', `0x${data.toString('hex')}`]);
}

/** The EIP-712 payload the deployer signs: a phantom agent carrying the action hash. */
function typedData(hash, isMainnet) {
  return {
    types: {
      EIP712Domain: [
        { name: 'name', type: 'string' },
        { name: 'version', type: 'string' },
        { name: 'chainId', type: 'uint256' },
        { name: 'verifyingContract', type: 'address' },
      ],
      Agent: [
        { name: 'source', type: 'string' },
        { name: 'connectionId', type: 'bytes32' },
      ],
    },
    primaryType: 'Agent',
    domain: {
      name: 'Exchange',
      version: '1',
      chainId: 1337,
      verifyingContract: '0x0000000000000000000000000000000000000000',
    },
    message: { source: isMainnet ? 'a' : 'b', connectionId: hash },
  };
}

/** Sign `{type: evmUserModify, usingBigBlocks: enable}`; returns the request body for /exchange. */
function signedRequest(keystoreAccount, enable, nonce, isMainnet) {
  const action = { type: 'evmUserModify', usingBigBlocks: enable };
  const hash = actionHash(action, nonce);
  const signature = cast([
    'wallet',
    'sign',
    '--data',
    JSON.stringify(typedData(hash, isMainnet)),
    '--account',
    keystoreAccount,
  ]);
  const hex = signature.replace(/^0x/, '');
  if (hex.length !== 130) throw new HelperError(`unexpected signature from cast`);
  // Same shape as the SDK: r and s as minimal hex integers, v as a number.
  const asHex = (part) => `0x${BigInt(`0x${part}`).toString(16)}`;
  return {
    action,
    nonce,
    signature: { r: asHex(hex.slice(0, 64)), s: asHex(hex.slice(64, 128)), v: parseInt(hex.slice(128, 130), 16) },
    vaultAddress: null,
    expiresAfter: null,
  };
}

// ---------------------------------------------------------------------------
// Chain and API access
// ---------------------------------------------------------------------------

async function postJson(url, body) {
  const response = await fetch(url, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(20_000),
  });
  const text = await response.text();
  try {
    return JSON.parse(text);
  } catch {
    throw new HelperError(`unexpected response from ${url} (HTTP ${response.status}): ${text.slice(0, 200)}`);
  }
}

async function usingBigBlocks(chain, address) {
  const { url } = rpcUrlFor(chain, process.env);
  const reply = await postJson(url, { jsonrpc: '2.0', id: 1, method: 'eth_usingBigBlocks', params: [address] });
  if (typeof reply.result !== 'boolean') {
    throw new HelperError(`eth_usingBigBlocks failed: ${JSON.stringify(reply.error || reply)}`);
  }
  return reply.result;
}

async function coreRole(api, address) {
  const reply = await postJson(`${api}/info`, { type: 'userRole', user: address });
  return reply?.role ?? 'unknown';
}

// ---------------------------------------------------------------------------
// CLI
// ---------------------------------------------------------------------------

async function main(argv) {
  let command = 'status';
  let network = 'mainnet';
  let yes = false;
  let envFile = null;
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (['status', 'on', 'off'].includes(arg)) command = arg;
    else if (arg === 'testnet' || arg === '--testnet') network = 'testnet';
    else if (arg === 'mainnet' || arg === '--mainnet') network = 'mainnet';
    else if (arg === '--yes' || arg === '-y') yes = true;
    else if (arg === '--env-file') {
      envFile = argv[++i];
      if (!envFile) throw new HelperError('Missing configuration file path.');
    }
    else throw new HelperError(`unknown argument "${arg}" (expected status | on | off, testnet, --yes, --env-file PATH)`);
  }

  loadEnvFile(envFile ? path.resolve(envFile) : path.join(__dirname, '.env'));
  const keystoreAccount = accountName(process.env.XFN_KEYSTORE_ACCOUNT);
  const address = cast(['wallet', 'address', '--account', keystoreAccount]);

  const chain = CHAINS[network === 'mainnet' ? 'hyperliquid' : 'hyperliquid-testnet'];
  const api = API[network];
  const current = await usingBigBlocks(chain, address);
  console.log(`  ${chain.label}  deployer ${address}`);
  console.log(`  big blocks: ${current ? 'ON (deployments fit)' : 'off (small blocks only)'}`);
  if (command === 'status') return 0;

  const enable = command === 'on';
  if (current === enable) {
    console.log(`  Already ${enable ? 'on' : 'off'}; nothing to do.`);
    return 0;
  }

  const role = await coreRole(api, address);
  if (role === 'missing') {
    throw new HelperError(
      `${address} does not exist on HyperCore yet, so Hyperliquid will reject the action. Send it any ` +
        'amount on Hyperliquid first (for example a small USDC or HYPE transfer on HyperCore, or a ' +
        'deposit through the Hyperliquid app), then run this again.',
    );
  }

  if (!yes) {
    if (!process.stdin.isTTY) throw new HelperError('stdin is not a terminal; re-run with --yes.');
    const rl = readline.createInterface({ input: process.stdin, output: process.stdout });
    const answer = await rl.question(
      `  Sign evmUserModify(usingBigBlocks: ${enable}) for ${address} on ${network}? Type "yes": `,
    );
    rl.close();
    if (answer.trim().toLowerCase() !== 'yes') {
      console.log('  Aborted. Nothing was sent.');
      return 1;
    }
  }

  const request = signedRequest(keystoreAccount, enable, Date.now(), network === 'mainnet');
  const reply = await postJson(`${api}/exchange`, request);
  if (reply?.status !== 'ok') throw new HelperError(`Hyperliquid rejected the action: ${JSON.stringify(reply)}`);
  console.log('  Accepted by Hyperliquid. Waiting for HyperEVM to reflect it...');

  for (let attempt = 0; attempt < 20; attempt++) {
    if ((await usingBigBlocks(chain, address)) === enable) {
      console.log(`  big blocks: ${enable ? 'ON. The deployment can now be broadcast.' : 'off.'}`);
      return 0;
    }
    await new Promise((resolve) => setTimeout(resolve, 3000));
  }
  throw new HelperError('the action was accepted, but eth_usingBigBlocks has not changed yet; check again with "status"');
}

if (require.main === module) {
  main(process.argv.slice(2))
    .then((code) => process.exit(code))
    .catch((error) => {
      console.error(`\nerror: ${redact(error instanceof HelperError ? error.message : error?.stack || error)}\n`);
      process.exit(1);
    });
}

module.exports = { actionHash, msgpack, signedRequest, typedData };
