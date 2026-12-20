#!/usr/bin/env node
'use strict';

/**
 * Deterministic multi-chain deployment driver for XFN.
 *
 * Reads the deployment configuration from `deploy/.env`, then runs
 * `script/DeployFortisNetToken.s.sol` against Ethereum, BNB Smart Chain, Base, Avalanche and
 * Hyperliquid (or any subset, or their testnets).
 *
 * WHY THIS WRAPS FORGE RATHER THAN SIGNING TRANSACTIONS ITSELF
 *
 * The whole point of the Solidity script is that XFN lands on the same address on every chain, and
 * a CREATE2 address is `keccak256(0xff ++ factory ++ salt ++ keccak256(initCode))`. The creation
 * code in that hash embeds the constructor argument *and* the Solidity metadata hash, which covers
 * the compiler version, optimizer runs and `evm_version`. Building the deployment transaction in
 * JavaScript from a checked-in artifact would mean a second, independent path to that byte string,
 * and any drift between the two produces a different address rather than an error. So this script
 * never constructs a transaction: it shells out to the same `forge script` invocation the runbook
 * documents, with the same `foundry.toml`, and confines itself to the things forge does not do:
 *
 *   1. Resolving which chains to deploy to, and their RPC endpoints, from one place.
 *   2. A read-only preflight against every chain *before* the first broadcast -- the chain really
 *      is the chain it claims to be, the CREATE2 factory exists there, the deployer can pay, the
 *      token is not already deployed -- so a five-chain run fails on chain five before it has spent
 *      anything on chain one.
 *   3. Asserting that the predicted address is the same everywhere, which is the property the whole
 *      deployment exists to produce.
 *   4. Recording what ended up where, in `deploy/deployments.json`.
 *
 * Re-running is safe. The Solidity script is idempotent -- a chain that already has the token is a
 * no-op -- and the preflight skips those chains before forge is even started.
 *
 * The token's only administrative issuance is the constructor's genesis mint of XFN_INITIAL_SUPPLY to
 * XFN_ADMIN. That amount is part of the creation code, so the genesis chain (non-zero supply) and
 * the zero-supply chains get two different addresses, and a non-zero supply is refused when more
 * than one chain is selected: minting it on several chains would multiply the protocol-wide supply.
 *
 * Usage:
 *   XFN_INITIAL_SUPPLY=2000000000 node deploy/deploy.js ethereum   # the genesis chain, alone
 *   XFN_INITIAL_SUPPLY=0 node deploy/deploy.js bnb base avalanche hyperliquid
 *   node deploy/deploy.js --dry-run                 # simulate on all five mainnets, broadcast nothing
 *   node deploy/deploy.js                           # deploy to all five mainnets
 *   node deploy/deploy.js base avalanche            # deploy to a subset
 *   node deploy/deploy.js --testnet                 # the five testnet counterparts
 *   node deploy/deploy.js --list                    # print the chain registry and exit
 */

const { accountName, loadEnvFile, redact, spawnSync } = require('./security');
const fs = require('node:fs');
const path = require('node:path');
const readline = require('node:readline/promises');

const {
  CHAINS,
  DEFAULT_MAINNETS,
  DEFAULT_TESTNETS,
  chainOnNetwork,
  resolveChain,
  rpcUrlFor,
  verifierUrlFor,
} = require('./chains');

const EVM_ROOT = path.resolve(__dirname, '..');
const FORGE_SCRIPT = 'script/DeployFortisNetToken.s.sol';
const RECORD_PATH = path.join(__dirname, 'deployments.json');

/**
 * Arachnid's deterministic deployment proxy, which forge routes `new X{salt: ...}()` through when
 * broadcasting. Kept here only so the preflight can check it exists; the Solidity script reverts
 * with `Create2FactoryMissing` if it does not, but that revert costs a simulation round trip per
 * chain and reports one chain at a time.
 */
const CREATE2_FACTORY = '0x4e59b44847b379578588920cA78FbF26c0B4956C';

/** `MAX_SUPPLY` of the token in whole XFN, and its decimals; `XFN_INITIAL_SUPPLY` is in whole XFN. */
const MAX_SUPPLY_WHOLE = 2_000_000_000n;
const TOKEN_DECIMALS = 6n;

/**
 * The gas limit forge puts on this deployment, measured: the CREATE2 transaction consumes about
 * 4.44M, `eth_estimateGas` returns a little more, and forge multiplies that by its 130% buffer to
 * reach ~6.5M. Both preflight checks want that number rather than the amount actually burned --
 * forge refuses to broadcast when the balance will not cover the limit it sets, and a block has to
 * have room for the limit, not for the usage.
 */
const ESTIMATED_DEPLOY_GAS = 6_500_000n;

const RPC_TIMEOUT_MS = 20_000;

// ---------------------------------------------------------------------------
// OUTPUT
// ---------------------------------------------------------------------------

const useColor = process.stdout.isTTY && !process.env.NO_COLOR;
const paint = (code) => (text) => (useColor ? `\u001b[${code}m${text}\u001b[0m` : String(text));
const bold = paint('1');
const dim = paint('2');
const red = paint('31');
const green = paint('32');
const yellow = paint('33');
const cyan = paint('36');

const log = (...args) => console.log(...args.map(redact));
const heading = (text) => log(`\n${bold(text)}`);

class DeployError extends Error {}

// ---------------------------------------------------------------------------
// ENVIRONMENT
// ---------------------------------------------------------------------------

/**
 * Validate the deployment configuration. Everything that must match across chains is read once,
 * here, so a mismatch is impossible by construction: the same salt and admin go to every chain.
 */
function readConfig(env) {
  const errors = [];

  const salt = env.XFN_SALT;
  if (!salt || !salt.trim()) {
    errors.push('XFN_SALT is required (a free-form string, hashed to the CREATE2 salt; identical on every chain)');
  }

  const admin = env.XFN_ADMIN;
  if (!admin) {
    errors.push('XFN_ADMIN is required (the token administrator; identical on every chain)');
  } else if (!/^0x[0-9a-fA-F]{40}$/.test(admin)) {
    errors.push(`XFN_ADMIN is not a 20-byte address: ${admin}`);
  } else if (/^0x0{40}$/.test(admin)) {
    errors.push('XFN_ADMIN is the zero address');
  }

  // Required rather than defaulted: the genesis mint is the token's only administrative issuance,
  // so the amount must always be a deliberate decision. Whole XFN, so a runbook value cannot be off
  // by the six decimals.
  const rawSupply = (env.XFN_INITIAL_SUPPLY || '').trim().replace(/_/g, '');
  let initialSupply = null;
  if (!rawSupply) {
    errors.push(
      'XFN_INITIAL_SUPPLY is required (whole XFN minted to XFN_ADMIN at deployment; the genesis chain only, 0 elsewhere)',
    );
  } else if (!/^\d+$/.test(rawSupply)) {
    errors.push(`XFN_INITIAL_SUPPLY is not a whole number of XFN: ${env.XFN_INITIAL_SUPPLY}`);
  } else if (BigInt(rawSupply) > MAX_SUPPLY_WHOLE) {
    errors.push(`XFN_INITIAL_SUPPLY ${rawSupply} exceeds the ${MAX_SUPPLY_WHOLE} XFN cap`);
  } else {
    initialSupply = BigInt(rawSupply);
  }

  const keystoreAccount = accountName(env.XFN_KEYSTORE_ACCOUNT);

  if (errors.length) {
    throw new DeployError(`Configuration problems:\n${errors.map((e) => `  - ${e}`).join('\n')}`);
  }

  // The build settings are part of the creation code through the metadata hash, so a non-default
  // profile silently moves the address. Refuse rather than deploy half a set of chains to one
  // address and half to another.
  const profile = env.FOUNDRY_PROFILE;
  if (profile && profile !== 'default') {
    throw new DeployError(
      `FOUNDRY_PROFILE is set to "${profile}". Build settings are hashed into the creation code, so a\n` +
        'non-default profile changes the deployed address. Unset it and re-run.',
    );
  }

  return {
    salt: salt.trim(),
    admin,
    initialSupply,
    initialSupplyUnits: initialSupply * 10n ** TOKEN_DECIMALS,
    keystoreAccount,
  };
}

// ---------------------------------------------------------------------------
// JSON-RPC
// ---------------------------------------------------------------------------

let rpcRequestId = 0;

async function rpc(url, method, params = []) {
  const response = await fetch(url, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ jsonrpc: '2.0', id: ++rpcRequestId, method, params }),
    signal: AbortSignal.timeout(RPC_TIMEOUT_MS),
  });

  if (!response.ok) throw new Error(`HTTP ${response.status} ${response.statusText}`);

  const body = await response.json();
  if (body.error) throw new Error(`${method}: ${body.error.message || JSON.stringify(body.error)}`);
  return body.result;
}

const toBigInt = (hex) => (hex == null ? 0n : BigInt(hex));
const hasCode = (code) => typeof code === 'string' && code !== '0x' && code.length > 2;

/**
 * Format wei as a decimal string, trailing zeros trimmed.
 *
 * `precision` is the usual number of decimals, but it gives way when an amount is small enough that
 * it would print as "0". Gas can be genuinely tiny -- Avalanche Fuji quotes 160 wei, so a whole
 * deployment there costs about a billionth of an AVAX -- and rendering that as "0" turns a correct
 * shortfall into "top up by at least 0 AVAX". Below the cutoff, show the first significant digits
 * instead.
 */
function formatUnits(value, decimals = 18, precision = 6) {
  const base = 10n ** BigInt(decimals);
  const whole = value / base;
  const remainder = value % base;
  if (remainder === 0n) return `${whole}`;

  const digits = remainder.toString().padStart(decimals, '0');
  let width = precision;
  if (whole === 0n) {
    const firstSignificant = digits.search(/[1-9]/);
    if (firstSignificant >= precision) width = Math.min(firstSignificant + 3, decimals);
  }

  const fraction = digits.slice(0, width).replace(/0+$/, '');
  return fraction ? `${whole}.${fraction}` : `${whole}`;
}

const formatGwei = (wei) => formatUnits(wei, 9, 3);

// ---------------------------------------------------------------------------
// FORGE
// ---------------------------------------------------------------------------

function forgeEnv(config) {
  return {
    XFN_SALT: config.salt,
    XFN_ADMIN: config.admin,
    XFN_INITIAL_SUPPLY: config.initialSupply.toString(),
  };
}

function walletArgs(config) {
  return ['--account', config.keystoreAccount];
}

function requireForge() {
  const probe = spawnSync('forge', ['--version'], { encoding: 'utf8' });
  if (probe.error || probe.status !== 0) {
    throw new DeployError('`forge` is not on PATH. Install Foundry: https://getfoundry.sh');
  }
  return probe.stdout.split('\n')[0].trim();
}

/**
 * Run `predict()` once, offline. A CREATE2 address does not depend on the chain, so one run gives
 * the address for every chain -- and it comes from the same code that will deploy, rather than from
 * a second implementation of the same hash here.
 */
function predictAddress(config) {
  const result = spawnSync('forge', ['script', FORGE_SCRIPT, '--sig', 'predict()', '--json'], {
    cwd: EVM_ROOT,
    encoding: 'utf8',
    env: forgeEnv(config),
    maxBuffer: 64 * 1024 * 1024,
  });

  if (result.error) throw new DeployError(`Could not run forge: ${result.error.message}`);
  if (result.status !== 0) {
    throw new DeployError(`forge script --sig "predict()" failed:\n${redact(result.stderr || result.stdout)}`);
  }

  for (const line of result.stdout.split('\n')) {
    if (!line.startsWith('{')) continue;

    let parsed;
    try {
      parsed = JSON.parse(line);
    } catch {
      continue;
    }

    const address = parsed?.returns?.token?.value;
    if (!address) continue;

    // `_report` logs the init-code hash on the line after its label. It is not needed to deploy,
    // only to compare against another operator's run, so treat it as best-effort.
    const logs = Array.isArray(parsed.logs) ? parsed.logs : [];
    const labelIndex = logs.findIndex((entry) => entry.startsWith('initCodeHash'));
    const initCodeHash = labelIndex >= 0 ? (logs[labelIndex + 1] || '').trim() : null;

    return { address, initCodeHash: /^0x[0-9a-fA-F]{64}$/.test(initCodeHash || '') ? initCodeHash : null };
  }

  throw new DeployError(`Could not read the predicted address from forge output:\n${redact(result.stdout)}`);
}

/** Short commit and dirty flag, recorded so two chains can be shown to come from the same source. */
function gitProvenance() {
  const run = (args) => spawnSync('git', args, { cwd: EVM_ROOT, encoding: 'utf8' });
  const head = run(['rev-parse', '--short', 'HEAD']);
  if (head.status !== 0) return null;
  const status = run(['status', '--porcelain']);
  return {
    commit: head.stdout.trim(),
    dirty: status.status === 0 && status.stdout.trim().length > 0,
  };
}

// ---------------------------------------------------------------------------
// PREFLIGHT
// ---------------------------------------------------------------------------

/**
 * Two per-gas figures, because one number cannot answer both questions the preflight has.
 *
 * `price` is what the chain charges right now (`eth_gasPrice`, roughly `baseFee + tip`). A balance
 * below `price * gasLimit` cannot pay for the deployment under any reading, so that is the hard
 * floor.
 *
 * `cap` is the same thing with the base fee doubled, which is the headroom an EIP-1559 sender
 * normally leaves for the base fee climbing while the transaction is pending, and the ceiling the
 * balance has to cover if the fee is capped that way. It is a budget, not a cost: the difference
 * between the cap and the settled price is never spent. Treating it as a requirement would block
 * deployments that succeed -- measured against a local node, a balance of exactly `price *
 * gasLimit` deploys fine and settles at well under half of it -- so the caller warns on this one
 * and errors only on the floor.
 *
 * Either may be null when the endpoint does not serve that data.
 */
async function estimateGasFees(url, result) {
  let price = null;
  try {
    price = toBigInt(await rpc(url, 'eth_gasPrice'));
  } catch {
    /* reported by the caller */
  }

  let cap = null;
  if (result.baseFee) {
    let tip = 0n;
    try {
      tip = toBigInt(await rpc(url, 'eth_maxPriorityFeePerGas'));
    } catch {
      // Not every node implements it; the base-fee doubling is the dominant term regardless.
    }
    cap = result.baseFee * 2n + tip;
  }

  // A pre-1559 chain reports no base fee, so the price is the whole story there.
  if (cap && price && price > cap) cap = price;
  return { price, cap: cap || price };
}

/**
 * Read-only inspection of one chain. Never throws: a chain that cannot be reached is a result with
 * errors on it, so one unreachable RPC does not hide the state of the other four.
 */
async function preflight(chain, config, predicted) {
  const { url, fromEnv } = rpcUrlFor(chain, process.env);
  const result = {
    chain,
    rpcFromEnv: fromEnv,
    errors: [],
    warnings: [],
    alreadyDeployed: false,
    balance: null,
    minCost: null,
    budget: null,
    blockGasLimit: null,
  };

  try {
    const [chainIdHex, factoryCode, tokenCode, latestBlock] = await Promise.all([
      rpc(url, 'eth_chainId'),
      rpc(url, 'eth_getCode', [CREATE2_FACTORY, 'latest']),
      rpc(url, 'eth_getCode', [predicted.address, 'latest']),
      rpc(url, 'eth_getBlockByNumber', ['latest', false]),
    ]);

    const reported = Number(toBigInt(chainIdHex));
    if (reported !== chain.chainId) {
      result.errors.push(`RPC reports chain ID ${reported}, expected ${chain.chainId} -- wrong endpoint`);
      return result; // Everything below would be measured against the wrong chain.
    }

    if (!hasCode(factoryCode)) {
      result.errors.push(
        `the CREATE2 factory ${CREATE2_FACTORY} is not deployed here, so the token cannot land on its ` +
          'deterministic address (the Solidity script refuses rather than falling back to a nonce-derived one)',
      );
    }

    result.alreadyDeployed = hasCode(tokenCode);
    result.blockGasLimit = toBigInt(latestBlock?.gasLimit);
    result.baseFee = latestBlock?.baseFeePerGas ? toBigInt(latestBlock.baseFeePerGas) : null;
  } catch (error) {
    result.errors.push(`RPC unreachable: ${error.message}`);
    return result;
  }

  // Can the deployer pay? Two thresholds, because the honest answer has two parts: what the
  // deployment costs at the current gas price, and what it could cost if the base fee climbs while
  // the transaction is pending. Short of the first is an error; between the two is a warning.
  const fees = await estimateGasFees(url, result);
  result.minCost = fees.price ? fees.price * ESTIMATED_DEPLOY_GAS : null;
  result.budget = fees.cap ? fees.cap * ESTIMATED_DEPLOY_GAS : null;

  if (!config.deployer) {
    result.warnings.push(
      'the deployer address is unknown, so its balance was not checked -- set XFN_DEPLOYER to the ' +
        'keystore account address to check it before broadcasting',
    );
  } else {
    try {
      result.balance = toBigInt(await rpc(url, 'eth_getBalance', [config.deployer, 'latest']));
    } catch {
      result.warnings.push('could not read the deployer balance from this endpoint');
    }
  }

  if (result.balance !== null && !result.alreadyDeployed) {
    if (result.minCost) {
      const currency = chain.currency;
      if (result.balance < result.minCost) {
        result.errors.push(
          `the deployer holds ${formatUnits(result.balance)} ${currency}, short of the ` +
            `${formatUnits(result.minCost)} ${currency} this deployment costs at the current gas price ` +
            `(${formatGwei(fees.price)} gwei x ${formatUnits(ESTIMATED_DEPLOY_GAS, 6, 1)}M gas): ` +
            `top up by at least ${formatUnits(result.minCost - result.balance)} ${currency}`,
        );
      } else if (result.budget && result.balance < result.budget) {
        result.warnings.push(
          `the deployer holds ${formatUnits(result.balance)} ${currency}, enough at the current gas ` +
            `price but not if the base fee doubles while the transaction is pending ` +
            `(${formatUnits(result.budget)} ${currency}). Unused gas is refunded, so topping up by ` +
            `${formatUnits(result.budget - result.balance)} ${currency} only buys margin.`,
        );
      }
    } else if (result.balance === 0n) {
      // No fee data from this endpoint, so the threshold is unknown -- but zero is short of any of it.
      result.errors.push(`the deployer holds no ${chain.currency}`);
    } else {
      result.warnings.push(
        `could not read this chain's gas price, so ${formatUnits(result.balance)} ${chain.currency} ` +
          'was not checked against the cost of deploying',
      );
    }
  }

  // A block that cannot hold the deployment is not an error the node reports: the transaction is
  // accepted and then never included. Compare against the limit the chain is serving now rather
  // than a number written into the registry, because those get raised.
  // HyperEVM: only big blocks can hold this deployment, and an address that is not opted into them
  // gets its transaction accepted and then never included. Check the deployer's flag up front.
  let bigBlocksEnabled = false;
  if (chain.bigBlocks && !result.alreadyDeployed) {
    if (!config.deployer) {
      result.warnings.push('could not check the big-blocks flag: the deployer address is unknown');
    } else {
      try {
        bigBlocksEnabled = (await rpc(url, 'eth_usingBigBlocks', [config.deployer])) === true;
        if (!bigBlocksEnabled) {
          result.errors.push(
            `the deployer ${config.deployer} is not opted into big blocks, so this deployment would be ` +
              `accepted and never included. ${chain.gasLimitHint}`,
          );
        }
      } catch (error) {
        result.errors.push(`could not read the deployer's big-blocks flag (${error.message})`);
      }
    }
  }

  if (
    result.blockGasLimit &&
    result.blockGasLimit < ESTIMATED_DEPLOY_GAS &&
    !result.alreadyDeployed &&
    !bigBlocksEnabled &&
    !chain.bigBlocks
  ) {
    result.warnings.push(
      `the latest block's gas limit is ${formatUnits(result.blockGasLimit, 6, 2)}M, below the ` +
        `~${formatUnits(ESTIMATED_DEPLOY_GAS, 6, 1)}M this deployment needs. ` +
        (chain.gasLimitHint || 'Check how this chain raises the limit for a deployment of this size.'),
    );
  }

  return result;
}

function printPreflight(results) {
  for (const result of results) {
    const { chain } = result;
    const status = result.errors.length
      ? red('FAIL')
      : result.alreadyDeployed
        ? cyan('SKIP')
        : result.warnings.length
          ? yellow('WARN')
          : green(' OK ');

    log(`\n  [${status}] ${bold(chain.label)} ${dim(`chainId ${chain.chainId}`)}`);
    log(`         rpc      ${result.rpcFromEnv ? chain.envPrefix + '_RPC_URL' : 'public default'}`);

    if (result.balance !== null) {
      log(`         balance  ${formatUnits(result.balance)} ${chain.currency}`);
    }
    if (result.minCost && !result.alreadyDeployed) {
      const margin =
        result.budget && result.budget > result.minCost
          ? dim(`  (${formatUnits(result.budget)} with headroom for a rising base fee)`)
          : '';
      log(`         needs    ${formatUnits(result.minCost)} ${chain.currency}${margin}`);
    }
    if (result.alreadyDeployed) log(`         ${cyan('already deployed at this address -- nothing to do')}`);

    for (const warning of result.warnings) log(`         ${yellow('warning:')} ${warning}`);
    for (const error of result.errors) log(`         ${red('error:')} ${error}`);
  }
}

// ---------------------------------------------------------------------------
// BROADCAST
// ---------------------------------------------------------------------------

function deployTo(chain, config, options) {
  const { url } = rpcUrlFor(chain, process.env);
  const args = ['script', FORGE_SCRIPT, '--sig', 'run()', '--rpc-url', url, ...walletArgs(config)];

  if (!options.dryRun) args.push('--broadcast');
  if (options.resume) args.push('--resume');
  if (chain.legacy) args.push('--legacy');

  if (options.verify && !options.dryRun) {
    const verifierUrl = verifierUrlFor(chain, process.env);
    const apiKey = process.env.ETHERSCAN_API_KEY;

    // The Etherscan key is never put on the command line, where it would show in this script's log
    // and in the process list: forge reads ETHERSCAN_API_KEY from the environment it is given.
    if (verifierUrl) {
      args.push('--verify', '--verifier-url', verifierUrl);
    } else if (chain.verifier === 'blockscout') {
      args.push('--verify', '--verifier', 'blockscout', '--verifier-url', chain.verifierApiUrl);
    } else if (chain.verifier === 'routescan') {
      // Routescan's Etherscan-compatible API accepts any placeholder key.
      args.push('--verify', '--verifier-url', chain.verifierApiUrl, '--etherscan-api-key', 'verifyContract');
    } else if (chain.verifier === 'sourcify') {
      // Not through forge: forge 1.3 calls Sourcify's API v1, which Sourcify has removed. The
      // contract is submitted to API v2 after the deployment instead (verifyOnSourcify).
    } else if (chain.verifier === 'etherscan' && apiKey) {
      args.push('--verify');
    } else {
      log(
        yellow(
          `  note: skipping verification on ${chain.label} -- ` +
            (chain.verifier === 'etherscan'
              ? 'ETHERSCAN_API_KEY is not set'
              : `set ${chain.envPrefix}_VERIFIER_URL to a verifier this chain supports`),
        ),
      );
    }
  }

  heading(`${options.dryRun ? 'Simulating' : 'Deploying'} on ${chain.label} (chain ${chain.chainId})`);
  const env = forgeEnv(config);
  const result = spawnSync('forge', args, { cwd: EVM_ROOT, stdio: 'inherit', env });
  if (result.error) return { ok: false, reason: result.error.message };
  return result.status === 0 ? { ok: true } : { ok: false, reason: `forge exited with code ${result.status}` };
}

/**
 * Check, before anything is broadcast, that every chain's verifier will accept the source:
 * Etherscan-family chains need ETHERSCAN_API_KEY on a plan that covers that chain (the free plan does
 * not cover every chain, and the API says so per chain ID); Routescan, Sourcify and Blockscout need no
 * key but must answer; chains without a known verifier need <PREFIX>_VERIFIER_URL. Returns problems.
 */
async function checkExplorerAccess(chains) {
  const problems = [];
  const apiKey = (process.env.ETHERSCAN_API_KEY || '').trim();
  const get = async (url) => {
    const response = await fetch(url, {
      headers: { 'user-agent': 'fortisnet-deploy/1.0' },
      signal: AbortSignal.timeout(RPC_TIMEOUT_MS),
    });
    const text = await response.text();
    let body = null;
    try {
      body = JSON.parse(text);
    } catch {
      /* not JSON */
    }
    return { status: response.status, body, text };
  };

  // The Etherscan key is checked as a whole first. Its plan is not reported by the API, and the
  // daily credit limit does not tell a free key from an entry-level paid one, so what decides is
  // whether Etherscan accepts the key on every chain this run verifies there (below). A free key
  // is refused on Base, BNB and other chains with "Free API access is not supported".
  const etherscanChains = chains.filter((c) => c.verifier === 'etherscan' && !verifierUrlFor(c, process.env));
  const freePlanChains = [];
  if (etherscanChains.length && apiKey) {
    try {
      const { body } = await get(
        `https://api.etherscan.io/v2/api?chainid=1&module=getapilimit&action=getapilimit&apikey=${encodeURIComponent(apiKey)}`,
      );
      const limit = body?.result;
      if (body?.status === '1' && limit && typeof limit === 'object') {
        log(
          `  ${'Etherscan key'.padEnd(24)} ${dim(
            `${limit.creditsAvailable} of ${limit.creditLimit} credits left (${limit.limitInterval}); ` +
              `must be accepted on: ${etherscanChains.map((c) => c.label).join(', ')}`,
          )}`,
        );
        if (Number(limit.creditsAvailable) < 50) {
          problems.push(`Etherscan key: only ${limit.creditsAvailable} API credits left until the limit resets`);
        }
      } else {
        problems.push(`Etherscan key: the API rejected it (${body?.result || body?.message || 'no response'})`);
      }
    } catch (error) {
      problems.push(`Etherscan key: could not reach the Etherscan API (${error.message})`);
    }
  }

  for (const chain of chains) {
    const override = verifierUrlFor(chain, process.env);
    let problem = null;
    try {
      if (override) {
        log(`  ${chain.label.padEnd(24)} ${dim(`custom verifier ${override} (not probed)`)}`);
        continue;
      } else if (chain.verifier === 'etherscan') {
        if (!apiKey) {
          problem = `${chain.label}: ETHERSCAN_API_KEY is not set`;
        } else {
          const url =
            `https://api.etherscan.io/v2/api?chainid=${chain.chainId}&module=proxy&action=eth_blockNumber` +
            `&apikey=${encodeURIComponent(apiKey)}`;
          const { body, text } = await get(url);
          if (!body || typeof body.result !== 'string' || !body.result.startsWith('0x')) {
            const reason = body?.result || body?.message || text.slice(0, 120);
            if (/free api access is not supported/i.test(reason)) {
              freePlanChains.push(chain);
              problem = `${chain.label}: the Etherscan key is on the FREE plan, which does not cover chain ${chain.chainId}`;
            } else {
              problem = `${chain.label}: Etherscan rejected the API key for chain ${chain.chainId} (${reason})`;
            }
          }
        }
      } else if (chain.verifier === 'blockscout') {
        const { status, body } = await get(`${chain.verifierApiUrl}?module=block&action=eth_block_number`);
        if (status !== 200 || !body || typeof body.result !== 'string') {
          problem = `${chain.label}: the Blockscout API at ${chain.verifierApiUrl} did not answer (HTTP ${status})`;
        }
      } else if (chain.verifier === 'routescan') {
        const { body } = await get(`${chain.verifierApiUrl}/api?module=proxy&action=eth_blockNumber&apikey=verifyContract`);
        if (!body || typeof body.result !== 'string' || !body.result.startsWith('0x')) {
          problem = `${chain.label}: the Routescan verifier at ${chain.verifierApiUrl} did not answer`;
        }
      } else if (chain.verifier === 'sourcify') {
        const { body } = await get('https://sourcify.dev/server/chains');
        const entry = Array.isArray(body) ? body.find((c) => c.chainId === chain.chainId) : null;
        if (!entry || entry.supported === false) {
          problem = `${chain.label}: Sourcify does not list chain ${chain.chainId} as supported`;
        }
      } else {
        problem = `${chain.label}: no verifier is known; set ${chain.envPrefix}_VERIFIER_URL`;
      }
    } catch (error) {
      problem = `${chain.label}: could not reach the explorer API (${error.message})`;
    }

    if (problem) problems.push(problem);
    else {
      const how = {
        etherscan: 'Etherscan key accepted for this chain',
        routescan: 'Routescan (Snowtrace), no key needed',
        sourcify: 'Sourcify, no key needed',
        blockscout: 'Blockscout, no key needed',
      }[chain.verifier];
      log(`  ${chain.label.padEnd(24)} ${green('ok')}  ${dim(how)}`);
    }
    if (problem) log(`  ${chain.label.padEnd(24)} ${red('no')}  ${dim(problem.slice(chain.label.length + 2))}`);
  }
  if (freePlanChains.length) {
    problems.unshift(
      `ETHERSCAN_API_KEY is a free-plan key. Set a key on a paid Etherscan plan (https://etherscan.io/apis); ` +
        `it is required for ${freePlanChains.map((c) => c.label).join(', ')}`,
    );
  }
  return problems;
}

/**
 * Verify a deployed token through Sourcify API v2 (POST /v2/verify/{chainId}/{address}), with the
 * standard-JSON input forge builds for this exact compilation and the creation transaction, then poll
 * until the job completes. Used for chains whose explorer reads Sourcify (e.g. Robinhood's Blockscout).
 * Returns true on a match.
 */
async function verifyOnSourcify(chain, address, txHash) {
  const env = {};
  const standardJson = spawnSync(
    'forge',
    [
      'verify-contract',
      address,
      'src/FortisNetToken.sol:FortisNetToken',
      '--chain-id',
      String(chain.chainId),
      '--show-standard-json-input',
    ],
    { cwd: EVM_ROOT, encoding: 'utf8', env, maxBuffer: 64 * 1024 * 1024 },
  );
  if (standardJson.status !== 0) {
    log(yellow(`  ${chain.label}: could not build the standard-JSON input for Sourcify`));
    return false;
  }

  let compilerVersion;
  try {
    const artifact = JSON.parse(fs.readFileSync(path.join(EVM_ROOT, 'out', 'FortisNetToken.sol', 'FortisNetToken.json'), 'utf8'));
    const metadata = typeof artifact.rawMetadata === 'string' ? JSON.parse(artifact.rawMetadata) : artifact.metadata;
    compilerVersion = metadata.compiler.version;
  } catch (error) {
    log(yellow(`  ${chain.label}: could not read the compiler version from the build artifact (${error.message})`));
    return false;
  }

  const base = 'https://sourcify.dev/server/v2';
  try {
    const submit = await fetch(`${base}/verify/${chain.chainId}/${address}`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({
        stdJsonInput: JSON.parse(standardJson.stdout),
        compilerVersion,
        contractIdentifier: 'src/FortisNetToken.sol:FortisNetToken',
        ...(txHash ? { creationTransactionHash: txHash } : {}),
      }),
      signal: AbortSignal.timeout(60_000),
    });
    const submitted = await submit.json();
    if (!submitted.verificationId) {
      // 409: already verified -- that is a success, not a failure.
      if (submit.status === 409) {
        log(green(`  ${chain.label}: already verified on Sourcify`));
        return true;
      }
      log(yellow(`  ${chain.label}: Sourcify refused the submission (HTTP ${submit.status}: ${JSON.stringify(submitted).slice(0, 200)})`));
      return false;
    }
    log(dim(`  ${chain.label}: submitted to Sourcify (job ${submitted.verificationId})`));
    for (let attempt = 0; attempt < 36; attempt++) {
      await new Promise((resolve) => setTimeout(resolve, 5000));
      const job = await (await fetch(`${base}/verify/${submitted.verificationId}`, { signal: AbortSignal.timeout(30_000) })).json();
      if (!job.isJobCompleted) continue;
      if (job.contract?.match) {
        log(green(`  ${chain.label}: verified on Sourcify (${job.contract.match})`));
        return true;
      }
      log(yellow(`  ${chain.label}: Sourcify could not verify (${JSON.stringify(job.error).slice(0, 200)})`));
      return false;
    }
    log(yellow(`  ${chain.label}: Sourcify job ${submitted.verificationId} still pending; check it later`));
    return false;
  } catch (error) {
    log(yellow(`  ${chain.label}: could not reach Sourcify (${error.message})`));
    return false;
  }
}

/** Confirm on chain, rather than trusting forge's exit code, that the code is really there. */
async function confirmDeployment(chain, predicted) {
  const { url } = rpcUrlFor(chain, process.env);
  try {
    return hasCode(await rpc(url, 'eth_getCode', [predicted.address, 'latest']));
  } catch {
    return null; // Unknown, not false: the deployment may well have succeeded.
  }
}

/** Best-effort transaction hash from the broadcast artifact forge just wrote. */
function broadcastTxHash(chain) {
  const dir = path.join(EVM_ROOT, 'broadcast', 'DeployFortisNetToken.s.sol', String(chain.chainId));
  try {
    const run = JSON.parse(fs.readFileSync(path.join(dir, 'run-latest.json'), 'utf8'));
    const transactions = run.transactions || [];
    const created = transactions.find((tx) => tx.transactionType === 'CREATE2') || transactions[0];
    return created?.hash || null;
  } catch {
    return null;
  }
}

// ---------------------------------------------------------------------------
// DEPLOYMENT RECORD
// ---------------------------------------------------------------------------

/**
 * Append to `deploy/deployments.json`, keyed by the deployed address. Keying by address rather than
 * by chain keeps a redeployment under a different salt or admin from overwriting the record of the
 * live one -- they are different tokens and both histories are worth keeping.
 */
/**
 * Refuse deployments the record says would duplicate supply or tokens. The CREATE2 address only
 * protects one configuration at a time: a second run with the genesis supply on another chain, or a
 * zero-supply run that also covers the genesis chain, would each succeed on chain and create a second
 * 2bn supply or a second, empty token beside the real one. `deployments.json` is the only memory
 * across runs, so it is checked here; commit it after every deployment.
 */
function checkRecordConflicts(predicted, config, chains, options) {
  // A missing file is a first deployment. A file that exists but cannot be read is not: treating
  // it as empty would silently switch these checks off, so it stops the run instead.
  let record = {};
  if (fs.existsSync(RECORD_PATH)) {
    try {
      record = JSON.parse(fs.readFileSync(RECORD_PATH, 'utf8'));
    } catch (error) {
      throw new DeployError(
        `${path.relative(process.cwd(), RECORD_PATH)} exists but could not be read (${error.message}). The ` +
          'genesis and second-token checks depend on it; repair it from git before deploying.',
      );
    }
  }

  // The genesis mint happens once per network: a testnet rehearsal must not block, or be blocked
  // by, the mainnet genesis. Recorded chains this registry no longer knows count as a network of
  // their own, so they never silently match.
  const networks = new Set(chains.map((chain) => chain.network));
  const sameNetwork = (key) => networks.has(CHAINS[key]?.network);

  const problems = [];
  for (const [address, bucket] of Object.entries(record)) {
    const recordedChains = Object.keys(bucket.chains || {});
    const sameToken = address.toLowerCase() === predicted.address.toLowerCase();
    const recordedGenesis = BigInt(bucket.initialSupply ?? '0');

    // With --genesis-each-chain the same token (same supply, so same address) is meant to hold its
    // own genesis supply on every chain; only a *different* genesis token on this network conflicts.
    if (config.initialSupply > 0n && recordedGenesis > 0n && !(sameToken && options.genesisEachChain)) {
      const elsewhere = recordedChains
        .filter(sameNetwork)
        .filter((key) => !sameToken || !chains.some((c) => c.key === key));
      if (elsewhere.length) {
        problems.push(
          `a genesis supply of ${recordedGenesis} XFN was already minted by ${address} on ${elsewhere.join(', ')}. ` +
            'The genesis mint happens once; every other chain deploys with XFN_INITIAL_SUPPLY=0.',
        );
      }
    }

    if (!sameToken && !options.allowSecondToken) {
      for (const chain of chains) {
        if (recordedChains.includes(chain.key)) {
          problems.push(
            `${chain.label} already has a XFN token at ${address}; this run would deploy a second one at ` +
              `${predicted.address}. Pass --allow-second-token only if that is intended.`,
          );
        }
      }
    }
  }

  if (problems.length) {
    throw new DeployError(
      `deploy/deployments.json conflicts with this deployment:\n${problems.map((p) => `  - ${p}`).join('\n')}`,
    );
  }
}

async function recordDeployment(predicted, config, entries, provenance) {
  let record = {};
  try {
    record = JSON.parse(fs.readFileSync(RECORD_PATH, 'utf8'));
  } catch {
    /* first run */
  }

  const bucket = (record[predicted.address] ||= {
    salt: config.salt,
    admin: config.admin,
    initialSupply: config.initialSupply.toString(),
    initCodeHash: predicted.initCodeHash,
    chains: {},
  });

  for (const { chain, txHash } of entries) {
    const existing = bucket.chains[chain.key];
    // When the deployment happened, from the chain rather than from this process's clock: a
    // later run that only fills in a missing entry must not restamp the others with today's date
    // and today's working tree. Falls back to the existing value, then to now.
    const onChain = txHash ? await deploymentTime(chain, txHash) : null;

    bucket.chains[chain.key] = {
      chainId: chain.chainId,
      label: chain.label,
      explorer: `${chain.explorer}/address/${predicted.address}`,
      ...(txHash ? { txHash } : {}),
      deployedAt: onChain ?? existing?.deployedAt ?? new Date().toISOString(),
      // Provenance describes the source the contract was built from, so it belongs to the first
      // record. Re-running from a dirty tree does not change what is already on chain.
      ...(existing?.commit
        ? { commit: existing.commit, dirtyTree: existing.dirtyTree }
        : provenance
          ? { commit: provenance.commit, dirtyTree: provenance.dirty }
          : {}),
    };
  }

  fs.writeFileSync(RECORD_PATH, `${JSON.stringify(record, null, 2)}\n`);
  log(dim(`\n  recorded in ${path.relative(process.cwd(), RECORD_PATH)}`));
}

/** The timestamp of the block a transaction landed in, or null when it cannot be read. */
async function deploymentTime(chain, txHash) {
  const { url } = rpcUrlFor(chain, process.env);
  try {
    const receipt = await rpc(url, 'eth_getTransactionReceipt', [txHash]);
    if (!receipt?.blockNumber) return null;
    const block = await rpc(url, 'eth_getBlockByNumber', [receipt.blockNumber, false]);
    if (!block?.timestamp) return null;
    return new Date(Number(toBigInt(block.timestamp)) * 1000).toISOString();
  } catch {
    return null;
  }
}

// ---------------------------------------------------------------------------
// CLI
// ---------------------------------------------------------------------------

const USAGE = `
${bold('XFN deterministic multi-chain deployment')}

  node deploy/deploy.js [options] [chain ...]

${bold('Chains')}   (default: the five mainnets, in this order)
  ${DEFAULT_MAINNETS.join(', ')}
  ${DEFAULT_TESTNETS.join(', ')}

${bold('Network')}   \`testnet\` or \`mainnet\`, as a bare word or a flag. It selects the network rather
          than a chain list, so it combines with named chains:

  node deploy/deploy.js                     the five mainnets
  node deploy/deploy.js testnet             the five testnets
  node deploy/deploy.js base                Base
  node deploy/deploy.js base testnet        Base Sepolia
  node deploy/deploy.js fuji                Fuji, as named
  node deploy/deploy.js fuji mainnet        Avalanche C-Chain

${bold('Options')}
  --dry-run         Simulate against each chain without broadcasting.
  --testnet         Same as the bare \`testnet\` keyword. \`--mainnet\` likewise.
  --all             Every chain in the registry, mainnets and testnets.
  --verify          Verify the source on each chain's explorer after deploying.
  --require-verify  Like --verify, but first confirm every chain's explorer accepts this run's
                    credentials, and refuse to broadcast anywhere if one does not.
  --genesis-each-chain
                    Allow a non-zero XFN_INITIAL_SUPPLY on several chains at once: each chain then
                    mints that supply to the admin, and the total across chains is the sum.
  --resume          Resume a partially broadcast run (passed through to forge).
  --keep-going      Continue to the next chain after a failure instead of stopping.
  --allow-second-token
                    Deploy even though deployments.json records a different XFN token on a selected
                    chain. Never needed for a normal rollout; a second genesis mint is never allowed.
  --yes, -y         Do not ask for confirmation. Required when stdin is not a terminal.
  --env-file PATH   Read configuration from PATH instead of deploy/.env.
  --list            Print the chain registry and exit.
  --help, -h        This message.

${bold('Configuration')}   (deploy/.env -- see evm/deploy/.env.example)
  XFN_SALT               Free-form string, hashed to the CREATE2 salt. Identical on every chain.
  XFN_ADMIN              Token administrator. Identical on every chain: it is a constructor
                          argument, so a different value is a different address.
  XFN_INITIAL_SUPPLY     Whole XFN minted to XFN_ADMIN at deployment, the token's only
                          administrative issuance. Non-zero on the genesis chain only (deployed
                          alone), 0 everywhere else. Also a constructor argument.
  <CHAIN>_RPC_URL         Endpoint override, e.g. ETHEREUM_RPC_URL, HYPERLIQUID_RPC_URL.
  ETHERSCAN_API_KEY       Used by --verify for Etherscan-family explorers (one v2 key covers them,
                          if the plan includes each chain). Blockscout explorers need no key.
  XFN_KEYSTORE_ACCOUNT   A \`cast wallet import\` keystore for signing.
`;

function parseArgs(argv) {
  const options = {
    chains: [],
    // null means "whatever network the named chains are on", which is not the same as 'mainnet':
    // it is what keeps a bare `fuji` from being read as a request for Avalanche C-Chain.
    network: null,
    dryRun: false,
    all: false,
    verify: false,
    resume: false,
    keepGoing: false,
    allowSecondToken: false,
    genesisEachChain: false,
    requireVerify: false,
    yes: false,
    list: false,
    help: false,
    envFile: null,
  };

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    switch (arg) {
      case '--dry-run':
      case '--simulate':
        options.dryRun = true;
        break;
      case 'testnet':
      case '--testnet':
      case '--testnets':
        options.network = 'testnet';
        break;
      case 'mainnet':
      case '--mainnet':
        options.network = 'mainnet';
        break;
      case '--all':
        options.all = true;
        break;
      case '--verify':
        options.verify = true;
        break;
      case '--resume':
        options.resume = true;
        break;
      case '--keep-going':
        options.keepGoing = true;
        break;
      case '--genesis-each-chain':
        options.genesisEachChain = true;
        break;
      case '--require-verify':
        options.requireVerify = true;
        break;
      case '--allow-second-token':
        options.allowSecondToken = true;
        break;
      case '--yes':
      case '-y':
        options.yes = true;
        break;
      case '--list':
        options.list = true;
        break;
      case '--help':
      case '-h':
        options.help = true;
        break;
      case '--env-file':
        options.envFile = argv[++i];
        if (!options.envFile) throw new DeployError('--env-file needs a path');
        break;
      default: {
        if (arg.startsWith('-')) throw new DeployError(`Unknown option: ${arg}\nRun with --help.`);
        const chain = resolveChain(arg);
        if (!chain) {
          throw new DeployError(`Unknown chain: ${arg}\nKnown chains: ${Object.keys(CHAINS).join(', ')}`);
        }
        if (!options.chains.includes(chain)) options.chains.push(chain);
      }
    }
  }

  return options;
}

/**
 * Which chains this run targets.
 *
 * `testnet` and `mainnet` are a network, not a chain list, so they compose with named chains:
 * `base testnet` is Base Sepolia. Without one, named chains are taken as given, so a bare `fuji`
 * stays Fuji instead of being promoted to Avalanche C-Chain.
 */
function selectChains(options) {
  if (!options.chains.length) {
    if (options.all) return Object.values(CHAINS);
    const keys = options.network === 'testnet' ? DEFAULT_TESTNETS : DEFAULT_MAINNETS;
    return keys.map((key) => CHAINS[key]);
  }

  if (options.network) {
    return options.chains.map((chain) => {
      const moved = chainOnNetwork(chain, options.network);
      if (!moved) {
        throw new DeployError(`${chain.label} has no ${options.network} counterpart in the registry.`);
      }
      return moved;
    });
  }

  // No network asked for, so the named chains decide. A run that mixes the two is a mistake worth
  // stopping: one address across five chains is the point, and half of them being testnets is not
  // a deployment anyone means to make.
  const networks = new Set(options.chains.map((chain) => chain.network));
  if (networks.size > 1) {
    const grouped = [...networks]
      .map((net) => `${net}: ${options.chains.filter((c) => c.network === net).map((c) => c.key).join(', ')}`)
      .join(' / ');
    throw new DeployError(
      `Refusing to deploy to mainnet and testnet chains in one run (${grouped}).\n` +
        'Run them separately, or name the chains once and pick the network with `testnet`/`mainnet`.',
    );
  }

  return options.chains;
}

function printRegistry() {
  heading('Chain registry');
  for (const chain of Object.values(CHAINS)) {
    const { fromEnv } = rpcUrlFor(chain, process.env);
    log(`\n  ${bold(chain.key)} ${dim(`(${chain.label}, chainId ${chain.chainId}, ${chain.currency})`)}`);
    if (chain.aliases.length) log(`    aliases  ${chain.aliases.join(', ')}`);
    log(`    rpc      ${fromEnv ? chain.envPrefix + '_RPC_URL' : 'public default'}`);
    log(`    explorer ${chain.explorer}`);
  }
  log('');
}

async function confirm(question) {
  const rl = readline.createInterface({ input: process.stdin, output: process.stdout });
  try {
    const answer = await rl.question(`${question} `);
    return /^y(es)?$/i.test(answer.trim());
  } finally {
    rl.close();
  }
}

// ---------------------------------------------------------------------------
// MAIN
// ---------------------------------------------------------------------------

async function main() {
  const options = parseArgs(process.argv.slice(2));

  if (options.help) {
    log(USAGE);
    return 0;
  }

  const candidates = options.envFile
    ? [path.resolve(options.envFile)]
    : [path.join(__dirname, '.env')];
  const envFile = candidates.find(candidate => fs.existsSync(candidate)) ?? candidates[0];
  const loaded = loadEnvFile(envFile);

  if (options.list) {
    printRegistry();
    return 0;
  }

  if (!loaded && !process.env.XFN_KEYSTORE_ACCOUNT) {
    throw new DeployError(
      `No configuration found. Looked in:\n  ${candidates.join('\n  ')}\n` +
        `Copy evm/deploy/.env.example to deploy/.env, fill it in, and \`chmod 600\` it.`,
    );
  }

  const config = readConfig(process.env);
  const chains = selectChains(options);
  if (config.initialSupply > 0n && chains.length > 1 && !options.genesisEachChain) {
    throw new DeployError(
      `XFN_INITIAL_SUPPLY is ${config.initialSupply} XFN but ${chains.length} chains are selected ` +
        `(${chains.map((c) => c.key).join(', ')}).\n` +
        'The genesis mint would run on every one of them and multiply the protocol-wide supply.\n' +
        'Deploy the genesis chain alone with the supply, and every other chain with XFN_INITIAL_SUPPLY=0,\n' +
        'or pass --genesis-each-chain if minting the supply on every selected chain is intended.',
    );
  }
  if (options.requireVerify) options.verify = true;
  const forgeVersion = requireForge();

  if (process.env.XFN_DEPLOYER && /^0x[0-9a-fA-F]{40}$/.test(process.env.XFN_DEPLOYER)) {
    config.deployer = process.env.XFN_DEPLOYER;
  }

  const provenance = gitProvenance();
  const predicted = predictAddress(config);
  checkRecordConflicts(predicted, config, chains, options);

  heading('Deployment');
  log(`  contract   FortisNetToken (XFN)`);
  log(
    `  address    ${bold(green(predicted.address))}  ` +
      dim('(identical on every chain deployed with this admin, salt and supply)'),
  );
  if (predicted.initCodeHash) log(`  initCode   ${predicted.initCodeHash}`);
  log(`  salt       "${config.salt}"`);
  log(`  admin      ${config.admin}`);
  log(
    `  genesis    ${config.initialSupply > 0n ? bold(yellow(`${config.initialSupply} XFN`)) : '0 XFN'} ` +
      dim('minted to admin at deployment; there is no later mint'),
  );
  log(`  deployer   ${config.deployer || dim('unknown (keystore; set XFN_DEPLOYER to report balances)')}`);
  log(`  signer     keystore ${config.keystoreAccount}`);
  log(`  toolchain  ${forgeVersion}`);
  if (provenance) {
    log(`  source     ${provenance.commit}${provenance.dirty ? yellow(' (uncommitted changes)') : ''}`);
  }
  const networks = [...new Set(chains.map((c) => c.network))];
  const network = networks.length === 1 ? networks[0] : networks.join(' + ');
  log(`  network    ${network === 'mainnet' ? bold(yellow('mainnet')) : cyan(network)}`);
  log(`  chains     ${chains.map((c) => c.label).join(', ')}`);

  if (provenance?.dirty) {
    log(
      yellow(
        '\n  The working tree has uncommitted changes. Build settings and source are hashed into the\n' +
          '  creation code, so deploy every chain from one commit or later chains will not match.',
      ),
    );
  }

  heading('Preflight');
  const results = await Promise.all(chains.map((chain) => preflight(chain, config, predicted)));
  printPreflight(results);

  const failed = results.filter((result) => result.errors.length);
  const pending = results.filter((result) => !result.alreadyDeployed).map((result) => result.chain);
  const skipped = results.filter((result) => result.alreadyDeployed).map((result) => result.chain);

  // Explorers are checked even when a balance check failed, so one run reports everything that
  // has to be fixed before anything can be broadcast.
  let explorerProblems = [];
  if (options.verify && pending.length) {
    heading('Explorer verification access');
    explorerProblems = await checkExplorerAccess(pending);
  }

  const blocking = [
    ...(failed.length
      ? [`${failed.length} of ${results.length} chains failed preflight (${failed.map((r) => r.chain.key).join(', ')})`]
      : []),
    ...(options.requireVerify ? explorerProblems.map((p) => `source verification would fail -- ${p}`) : []),
  ];
  if (blocking.length) {
    throw new DeployError(`${blocking.map((p) => `\n  - ${p}`).join('')}\n  Nothing was broadcast.`);
  }
  for (const problem of explorerProblems) log(yellow(`  note: ${problem}; that chain will deploy unverified`));

  if (skipped.length) {
    log(`\n  ${cyan('Already deployed:')} ${skipped.map((c) => c.label).join(', ')}`);
  }
  if (!pending.length) {
    // Still record: the file describes what is on chain, and a run that finds everything already
    // deployed is exactly when a missing entry gets filled in.
    if (!options.dryRun && skipped.length) {
      await recordDeployment(
        predicted,
        config,
        skipped.map(chain => ({ chain, txHash: broadcastTxHash(chain) })),
        provenance,
      );
    }
    log(green('\n  Every selected chain already has this token. Nothing to do.\n'));
    return 0;
  }

  if (!options.dryRun && !options.yes) {
    if (!process.stdin.isTTY) {
      throw new DeployError('stdin is not a terminal; re-run with --yes to deploy without confirmation.');
    }
    log(
      `\n  About to ${bold('broadcast real transactions')} on ${bold(network)} ` +
        `to ${bold(String(pending.length))} chain(s): ${pending.map((c) => c.label).join(', ')}`,
    );
    if (!(await confirm(`  Type "yes" to continue:`))) {
      log('\n  Aborted. Nothing was broadcast.\n');
      return 1;
    }
  }

  const succeeded = [];
  const failures = [];
  // Deployed, but forge's own verification step did not finish. Reported separately, because it
  // is a chore left to do rather than a deployment that did not happen.
  const unverified = [];

  for (const chain of pending) {
    const outcome = deployTo(chain, config, options);

    if (!outcome.ok) {
      // A non-zero exit from forge does not mean the deployment failed. `--verify` runs after
      // the broadcast, and an explorer that has not indexed the transaction yet fails the whole
      // command even though the contract is on chain. Ask the chain before believing forge.
      const deployed = options.dryRun ? false : await confirmDeployment(chain, predicted);
      if (deployed) {
        log(
          yellow(
            `\n  ${chain.label}: deployed, but forge reported "${outcome.reason}".\n` +
              '  The contract is on chain; this is almost always verification failing because the\n' +
              '  explorer has not indexed the transaction yet. Verify it separately:\n' +
              `    forge verify-contract ${predicted.address} src/FortisNetToken.sol:FortisNetToken \\\n` +
              `      --chain-id ${chain.chainId} --watch \\\n` +
              ({
                blockscout: `      --verifier blockscout --verifier-url ${chain.verifierApiUrl} \\\n`,
                sourcify: '      (Sourcify: forge 1.3 uses the removed API v1; submit to API v2 instead) \\\n',
                routescan: `      --verifier-url ${chain.verifierApiUrl} --etherscan-api-key verifyContract \\\n`,
              }[chain.verifier] ?? '') +
              `      --constructor-args $(cast abi-encode 'constructor(address,uint256)' ${config.admin} ${config.initialSupplyUnits})`,
          ),
        );
        unverified.push(chain);
        succeeded.push({ chain, txHash: broadcastTxHash(chain) });
        continue;
      }

      failures.push({ chain, reason: outcome.reason });
      log(red(`\n  ${chain.label}: ${outcome.reason}`));
      if (!options.keepGoing) {
        log(yellow('  Stopping. Re-run to continue from here (deployed chains are skipped), or use --keep-going.'));
        break;
      }
      continue;
    }

    if (options.dryRun) {
      succeeded.push({ chain, txHash: null });
      continue;
    }

    const confirmed = await confirmDeployment(chain, predicted);
    if (confirmed === false) {
      failures.push({ chain, reason: 'forge reported success but no code is present at the address' });
      if (!options.keepGoing) break;
      continue;
    }
    succeeded.push({ chain, txHash: broadcastTxHash(chain) });

    if (options.verify && chain.verifier === 'sourcify' && !verifierUrlFor(chain, process.env)) {
      if (!(await verifyOnSourcify(chain, predicted.address, broadcastTxHash(chain)))) unverified.push(chain);
    }
  }

  if (!options.dryRun) {
    // Record every chain that has the contract, including ones this run found already deployed.
    // The file describes the deployment, not this invocation, so a run that only fills in a
    // missing chain still leaves a complete picture.
    const alreadyThere = skipped.map(chain => ({ chain, txHash: broadcastTxHash(chain) }));
    const everything = [...succeeded, ...alreadyThere];
    if (everything.length) await recordDeployment(predicted, config, everything, provenance);
  }

  heading(options.dryRun ? 'Simulation summary' : 'Summary');
  log(`  address    ${bold(predicted.address)}`);
  for (const { chain } of succeeded) {
    const where = options.dryRun ? dim(' (simulated)') : `  ${chain.explorer}/address/${predicted.address}`;
    log(`  ${green('ok')}         ${chain.label}${where}`);
  }
  for (const chain of skipped) log(`  ${cyan('skipped')}    ${chain.label} ${dim('(already deployed)')}`);
  for (const chain of unverified) {
    log(`  ${yellow('unverified')} ${chain.label} ${dim('(deployed; source not verified yet)')}`);
  }
  for (const { chain, reason } of failures) log(`  ${red('failed')}     ${chain.label}: ${reason}`);
  const untouched = pending.filter(
    (chain) => !succeeded.some((s) => s.chain === chain) && !failures.some((f) => f.chain === chain),
  );
  for (const chain of untouched) log(`  ${dim('not run')}    ${chain.label}`);
  log('');

  return failures.length || untouched.length ? 1 : 0;
}

main()
  .then((code) => process.exit(code))
  .catch((error) => {
    if (error instanceof DeployError) {
      console.error(`\n${red('error:')} ${redact(error.message)}\n`);
    } else {
      console.error(`\n${red('error:')} ${redact(error?.stack || error)}\n`);
    }
    process.exit(1);
  });
