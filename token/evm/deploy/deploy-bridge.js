#!/usr/bin/env node
'use strict';

/**
 * Deploy and pair both ends of an InterledgerBridge route.
 *
 * A bridge is not one deployment but four irreversible decisions across two chains, and three of
 * them cannot be taken back:
 *
 *   1. `token.proposeChain(remote, EVM)` then `activateChain` -- permanent, must precede pairing
 *   2. deploy the bridge                   -- redeployable under a new salt, so the soft one
 *   3. `bridge.setCounterpart(...)`        -- ONE SHOT. A wrong pairing is not fixable
 *   4. `token.proposeBridgeMinter(bridge)` then `activateBridgeMinter` -- minting authority
 *
 * Steps 1 and 4 wait the token's fixed CONFIG_DELAY (2 days) between proposal and activation, so a
 * route takes TWO runs of this script:
 *
 *   run 1   propose the chain and the bridge minter on each token (both clocks start together; the
 *           minter is proposed at the bridge's predicted CREATE2 address), and deploy the bridges
 *   run 2   two days later: activate the chains, pair the bridges, activate the minters
 *
 * Running it early is harmless: it reports when each proposal becomes ready and does nothing else.
 *
 * The administrator in production is a Timelock or Safe, whose key is never in this file's
 * environment. When XFN_KEYSTORE_ACCOUNT is not XFN_ADMIN, the script still deploys bridges and sends the
 * permissionless activations with XFN_KEYSTORE_ACCOUNT, but writes every administrator-only call (proposals
 * and pairing) to deploy/admin-calls/ as Safe Transaction Builder batches -- wrapped in
 * scheduleBatch/executeBatch when the administrator is a TimelockController -- and stops so they can
 * be executed through governance before the next run.
 *
 * The ordering exists for a reason and this script enforces it rather than documenting it:
 *
 * - **Register before pairing.** `setCounterpart` reads the chain type the token has registered
 *   for the counterpart. An unregistered chain has no type, so every party is invalid for it and
 *   the call reverts. Registration is permanent, so it happens first and only once.
 * - **Deploy both, then pair.** The counterpart's address is knowable in advance through CREATE2,
 *   and pairing from that prediction would save a step. It is not worth it: `setCounterpart` can
 *   be called once, and a pairing written against an address that then fails to deploy leaves a
 *   bridge that can never be corrected. Both ends are deployed, both addresses are read back from
 *   their own chains, and only then is anything paired.
 * - **Everything is idempotent.** Each step checks the chain first, so an interrupted run is
 *   resumed by running it again.
 *
 * The two ends do NOT share an address: `remoteChainId` is a constructor argument, so each side has
 * its own creation code. Both are still deterministic. The tokens may not share one either: the
 * genesis chain's token minted its supply in the constructor and so sits at a different address from
 * the zero-supply chains. Set XFN_TOKEN_<CHAIN> (e.g. XFN_TOKEN_ETHEREUM) for any chain whose token
 * is not at XFN_TOKEN.
 *
 *   node deploy/deploy-bridge.js --dry-run          plan and preflight, write nothing
 *   node deploy/deploy-bridge.js base ethereum testnet
 */

const { accountName, loadEnvFile, redact, spawnSync } = require('./security');
const fs = require('node:fs');
const path = require('node:path');
const readline = require('node:readline/promises');

const { CHAINS, chainOnNetwork, resolveChain, rpcUrlFor, verifierUrlFor } = require('./chains');

const EVM_ROOT = path.resolve(__dirname, '..');
const FORGE_SCRIPT = 'script/DeployInterledgerBridge.s.sol';
const RECORD_PATH = path.join(__dirname, 'deployments.json');
const CREATE2_FACTORY = '0x4e59b44847b379578588920cA78FbF26c0B4956C';

/** `ChainTypes.EVM`. The only counterpart type this script pairs. */
const CHAIN_TYPE_EVM = 1;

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

const addressList = (raw) =>
  (raw ?? '')
    .split(',')
    .map((entry) => entry.trim())
    .filter(Boolean);

function readConfig(env) {
  const errors = [];
  const salt = (env.BRIDGE_SALT ?? '').trim();
  if (!salt) errors.push('BRIDGE_SALT is required (a free-form string, hashed to the CREATE2 salt)');

  const admin = env.XFN_ADMIN;
  if (!admin || !/^0x[0-9a-fA-F]{40}$/.test(admin)) {
    errors.push('XFN_ADMIN must be the token administrator address');
  }

  // The default token address; `tokenFor` applies per-chain XFN_TOKEN_<CHAIN> overrides, and
  // reports a chain that ends up with neither.
  const token = env.XFN_TOKEN || null;
  if (token && !/^0x[0-9a-fA-F]{40}$/.test(token)) {
    errors.push('XFN_TOKEN must be the deployed FortisNetToken address');
  }

  const groupA = addressList(env.VALIDATORS_A);
  const groupB = addressList(env.VALIDATORS_B);
  const quorumA = Number(env.QUORUM_A ?? groupA.length);
  const quorumB = Number(env.QUORUM_B ?? groupB.length);

  if (groupA.length === 0) errors.push('VALIDATORS_A is required (comma separated addresses)');
  if (groupB.length === 0) errors.push('VALIDATORS_B is required (comma separated addresses)');
  for (const address of [...groupA, ...groupB]) {
    if (!/^0x[0-9a-fA-F]{40}$/.test(address)) errors.push(`not an address: ${address}`);
  }

  // The contract refuses this, but the revert is a bare `InvalidConfiguration` from deep inside a
  // constructor. A mint needs a quorum from each group, so one key in both would look like two
  // validators and be one.
  const overlap = groupA.filter((a) => groupB.some((b) => b.toLowerCase() === a.toLowerCase()));
  if (overlap.length) {
    errors.push(
      `these addresses are in both validator groups, which the bridge refuses: ${overlap.join(', ')}. ` +
        'A mint needs a quorum from A and from B, so one key in both is one validator wearing two hats.',
    );
  }

  if (!(quorumA >= 1 && quorumA <= groupA.length)) errors.push('QUORUM_A must be between 1 and the size of group A');
  if (!(quorumB >= 1 && quorumB <= groupB.length)) errors.push('QUORUM_B must be between 1 and the size of group B');

  const keystoreAccount = accountName(env.XFN_KEYSTORE_ACCOUNT);

  if (env.FOUNDRY_PROFILE && env.FOUNDRY_PROFILE !== 'default') {
    errors.push(
      `FOUNDRY_PROFILE is "${env.FOUNDRY_PROFILE}". Build settings are hashed into the creation ` +
        'code, so a non-default profile changes the bridge address. Unset it.',
    );
  }

  if (errors.length) {
    throw new DeployError(`Configuration problems:\n${errors.map((e) => `  - ${e}`).join('\n')}`);
  }

  // Named `adminAddress` for history; it is the signer, and the administrator only when they match.
  const adminAddress = cast(['wallet', 'address', '--account', keystoreAccount]);
  const adminIsSigner = adminAddress.toLowerCase() === admin.toLowerCase();

  return {
    salt,
    admin,
    token,
    groupA,
    groupB,
    quorumA,
    quorumB,
    keystoreAccount,
    adminAddress,
    adminIsSigner,
  };
}

// ---------------------------------------------------------------------------
// CHAIN ACCESS (through cast, so this file keeps no dependencies of its own)
// ---------------------------------------------------------------------------

/**
 * The token on `chain`: XFN_TOKEN_<CHAIN KEY> when set, else XFN_TOKEN. The genesis chain's token
 * is at a different address from the zero-supply chains, because its supply is a constructor
 * argument, so a route touching it needs the override.
 */
function tokenFor(chain) {
  const name = `XFN_TOKEN_${chain.key.toUpperCase().replace(/[^A-Z0-9]/g, '_')}`;
  const token = process.env[name] || process.env.XFN_TOKEN;
  if (!token || !/^0x[0-9a-fA-F]{40}$/.test(token)) {
    throw new DeployError(`${chain.label}: set ${name} or XFN_TOKEN to the token address on that chain`);
  }
  return token;
}

const castEnv = (config, remote, localChain) => ({
  BRIDGE_SALT: config.salt,
  XFN_ADMIN: config.admin,
  XFN_TOKEN: tokenFor(localChain),
  REMOTE_CHAIN_ID: String(remote.chainId),
  VALIDATORS_A: config.groupA.join(','),
  VALIDATORS_B: config.groupB.join(','),
  QUORUM_A: String(config.quorumA),
  QUORUM_B: String(config.quorumB),
  // Only for a bridge that replaces another one; see "Replacing a bridge" in docs/bridge.md. Passed
  // on as given: this tool deploys a first pair, where both are unset.
  ...(process.env.BRIDGE_PREDECESSOR && { BRIDGE_PREDECESSOR: process.env.BRIDGE_PREDECESSOR }),
  ...(process.env.BRIDGE_PREDECESSOR_COUNTERPART && { BRIDGE_PREDECESSOR_COUNTERPART: process.env.BRIDGE_PREDECESSOR_COUNTERPART }),
});

function cast(args, options = {}) {
  const result = spawnSync('cast', args, { encoding: 'utf8', maxBuffer: 32 * 1024 * 1024, ...options });
  if (result.error) throw new DeployError(`could not run cast: ${result.error.message}`);
  if (result.status !== 0) {
    throw new DeployError(redact((result.stderr || result.stdout || '').trim()));
  }
  return result.stdout.trim();
}

/** A read against one chain. Returns null instead of throwing, for preflight. */
function read(chain, to, signature, args = []) {
  try {
    const { url } = rpcUrlFor(chain, process.env);
    return cast(['call', to, signature, ...args.map(String), '--rpc-url', url]);
  } catch {
    return null;
  }
}

/** The sender's transaction count, as this RPC currently reports it. */
function nonceOf(chain, address) {
  const { url } = rpcUrlFor(chain, process.env);
  return Number(cast(['nonce', address, '--rpc-url', url]));
}

/**
 * Wait until the RPC's nonce for `address` reaches `expected`.
 *
 * `cast send` returns when the transaction is mined, but a public endpoint behind a load balancer
 * can still answer `eth_getTransactionCount` from a node that has not caught up. The next sender
 * -- forge, picking its own nonce -- then reuses one and the node rejects it with "nonce too low",
 * after the script has already done something irreversible. Cheap to wait; expensive not to.
 */
function waitForNonce(chain, address, expected, timeoutMs = 60_000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      if (nonceOf(chain, address) >= expected) return true;
    } catch {
      /* transient; try again */
    }
    // Synchronous on purpose: this script is a sequence of irreversible steps, not a pipeline.
    spawnSync(process.execPath, ['-e', 'setTimeout(()=>{},1500)'], { timeout: 3000 });
  }
  log(yellow(`    warning: the RPC still reports a nonce below ${expected}; continuing anyway`));
  return false;
}

/** A state-changing call, sent by the administrator. */
function send(chain, config, to, signature, args, what) {
  const { url } = rpcUrlFor(chain, process.env);
  log(dim(`    ${what}`));
  const output = cast([
    'send',
    to,
    signature,
    ...args.map(String),
    '--rpc-url',
    url,
    '--account',
    config.keystoreAccount,
    '--json',
  ]);
  try {
    const receipt = JSON.parse(output);
    log(dim(`    -> ${receipt.transactionHash} (status ${receipt.status})`));
    // Let the endpoint catch up before anything else picks a nonce for this account.
    waitForNonce(chain, receipt.from ?? config.adminAddress, Number(receipt.nonce ?? 0) + 1);
    return receipt.transactionHash;
  } catch {
    return null;
  }
}

/** Administrator-only calls collected for a Safe, per chain key, when XFN_KEYSTORE_ACCOUNT is not the admin. */
const pendingAdminCalls = new Map();

/** Send an administrator-only call, or queue it for the Safe when this run does not hold the admin key. */
function adminCall(chain, config, to, signature, args, what) {
  if (config.adminIsSigner) return send(chain, config, to, signature, args, what);
  const data = cast(['calldata', signature, ...args.map(String)]);
  if (!pendingAdminCalls.has(chain.key)) pendingAdminCalls.set(chain.key, { chain, calls: [] });
  pendingAdminCalls.get(chain.key).calls.push({ to, data, what });
  log(yellow(`    queued for the administrator: ${what}`));
  return null;
}

/**
 * The administrator's Timelock minimum delay in seconds, or null when it is not a TimelockController.
 * "Not a Timelock" (a revert, or an EOA returning nothing) is told apart from "could not ask": a
 * connection failure stops the run, because guessing wrong writes a batch that cannot execute.
 */
function timelockDelay(chain, address) {
  const { url } = rpcUrlFor(chain, process.env);
  const result = spawnSync('cast', ['call', address, 'getMinDelay()(uint256)', '--rpc-url', url], {
    encoding: 'utf8',
  });
  if (result.status === 0) return result.stdout.trim().split(/\s+/)[0];
  const output = `${result.stderr || ''}${result.stdout || ''}`;
  if (/revert|decode|does not have any code|zero data|empty/i.test(output)) return null;
  throw new DeployError(
    `${chain.label}: could not tell whether the administrator ${address} is a TimelockController ` +
      `(${redact(output.trim()).slice(0, 200)}). Refusing to write an administrator batch that might be wrong.`,
  );
}

const PAUSE_ROLE_NAME = 'BRIDGE_MINTER_PAUSE_ROLE';
const GUARDIAN_ROLE_NAME = 'GUARDIAN_ROLE';

/**
 * The protections against a compromised administrator -- cancelling a proposal or pausing bridge
 * minting inside the 2-day window -- only work if the token's BRIDGE_MINTER_PAUSE_ROLE and the
 * bridge's GUARDIAN_ROLE sit with an emergency Safe that acts in one transaction, not with the
 * (usually Timelock) administrator they were bootstrapped on. With EMERGENCY_SAFE set this grants
 * both to it and revokes them from the administrator; without it, it only warns. Returns true
 * when it queued administrator calls that must be executed before the route is finished.
 */
function handOffEmergencyRoles(sides, config, options) {
  const safe = process.env.EMERGENCY_SAFE;
  if (safe && !/^0x[0-9a-fA-F]{40}$/.test(safe)) throw new DeployError(`EMERGENCY_SAFE is not an address: ${safe}`);
  if (safe && safe.toLowerCase() === config.admin.toLowerCase()) {
    throw new DeployError('EMERGENCY_SAFE must not be the administrator: the point is a second, faster key.');
  }

  heading('Emergency roles');
  const pauseRole = cast(['keccak', PAUSE_ROLE_NAME]);
  const guardianRole = cast(['keccak', GUARDIAN_ROLE_NAME]);
  let pendingAdminWork = false;
  const holds = (chain, contract, role, account) => {
    const value = read(chain, contract, 'hasRole(bytes32,address)(bool)', [role, account]);
    if (value === null) throw new DeployError(`${chain.label}: could not read hasRole on ${contract}`);
    return value === 'true';
  };

  for (const side of sides) {
    const targets = [
      { contract: side.token, role: pauseRole, name: `token ${PAUSE_ROLE_NAME}` },
      { contract: side.predicted, role: guardianRole, name: `bridge ${GUARDIAN_ROLE_NAME}` },
    ];
    for (const { contract, role, name } of targets) {
      const adminHolds = holds(side.chain, contract, role, config.admin);
      if (!safe) {
        if (adminHolds) {
          log(
            yellow(
              `  ${side.chain.label}: ${name} is still on the administrator. Until it is handed to an emergency\n` +
                '    Safe, nobody can cancel a hostile proposal faster than the administrator itself. Set\n' +
                '    EMERGENCY_SAFE and re-run to queue the hand-off.',
            ),
          );
        } else {
          log(dim(`  ${side.chain.label}: ${name} not on the administrator`));
        }
        continue;
      }
      const safeHolds = holds(side.chain, contract, role, safe);
      if (safeHolds && !adminHolds) {
        log(dim(`  ${side.chain.label}: ${name} held by the emergency Safe`));
        continue;
      }
      if (options.dryRun) {
        log(yellow(`  ${side.chain.label}: would hand ${name} to ${safe}`));
        continue;
      }
      // Grant first, so the role is never without a holder, then release it from the administrator.
      if (!safeHolds) {
        adminCall(side.chain, config, contract, 'grantRole(bytes32,address)', [role, safe], `grant ${name} to ${safe}`);
      }
      if (adminHolds) {
        adminCall(
          side.chain,
          config,
          contract,
          'revokeRole(bytes32,address)',
          [role, config.admin],
          `revoke ${name} from the administrator`,
        );
      }
      if (!config.adminIsSigner) pendingAdminWork = true;
    }
  }
  return pendingAdminWork && flushAdminCalls(config, 'emergency-roles');
}

/** A Safe Transaction Builder batch. */
const safeBatch = (chain, safe, name, transactions) => ({
  version: '1.0',
  chainId: String(chain.chainId),
  createdAt: Date.now(),
  meta: { name, description: name, ...(safe ? { createdFromSafeAddress: safe } : {}) },
  transactions: transactions.map(({ to, data }) => ({
    to,
    value: '0',
    data,
    contractMethod: null,
    contractInputsValues: null,
  })),
});

/**
 * Write queued administrator calls to deploy/admin-calls/ and report them. Returns true when anything
 * was written, meaning the run must stop until governance has executed it. A TimelockController
 * administrator gets a scheduleBatch file now and an executeBatch file for after its minimum delay;
 * any other administrator gets the calls as one batch for its Safe.
 */
function flushAdminCalls(config, stage) {
  if (pendingAdminCalls.size === 0) return false;
  const dir = path.join(__dirname, 'admin-calls');
  fs.mkdirSync(dir, { recursive: true });
  heading(`Administrator calls (${stage})`);

  for (const { chain, calls } of pendingAdminCalls.values()) {
    const stamp = new Date().toISOString().replace(/[:.]/g, '-');
    const minDelay = timelockDelay(chain, config.admin);
    const base = `${chain.key}-${stage}-${stamp}`;
    const written = [];

    if (minDelay !== null) {
      // TimelockController: the Safe schedules, waits the Timelock's own delay, then executes.
      const delay = minDelay.split(/\s+/)[0];
      const targets = `[${calls.map((c) => c.to).join(',')}]`;
      const values = `[${calls.map(() => '0').join(',')}]`;
      const payloads = `[${calls.map((c) => c.data).join(',')}]`;
      const zero = `0x${'0'.repeat(64)}`;
      const salt = cast(['keccak', `${config.salt}:${chain.key}:${stage}:${stamp}`]);
      const schedule = cast([
        'calldata',
        'scheduleBatch(address[],uint256[],bytes[],bytes32,bytes32,uint256)',
        targets,
        values,
        payloads,
        zero,
        salt,
        delay,
      ]);
      const execute = cast([
        'calldata',
        'executeBatch(address[],uint256[],bytes[],bytes32,bytes32)',
        targets,
        values,
        payloads,
        zero,
        salt,
      ]);
      const scheduleFile = path.join(dir, `${base}-1-schedule.json`);
      const executeFile = path.join(dir, `${base}-2-execute-after-${delay}s.json`);
      // The Safe that proposes to the Timelock is not knowable from the chain; name it with
      // ADMIN_SAFE so the batch records it, or leave the field out rather than writing a wrong one.
      const proposer = process.env.ADMIN_SAFE || null;
      fs.writeFileSync(scheduleFile, `${JSON.stringify(safeBatch(chain, proposer, `${base} schedule`, [{ to: config.admin, data: schedule }]), null, 2)}\n`);
      fs.writeFileSync(executeFile, `${JSON.stringify(safeBatch(chain, proposer, `${base} execute`, [{ to: config.admin, data: execute }]), null, 2)}\n`);
      written.push(scheduleFile, executeFile);
    } else {
      const file = path.join(dir, `${base}.json`);
      fs.writeFileSync(file, `${JSON.stringify(safeBatch(chain, config.admin, base, calls), null, 2)}\n`);
      written.push(file);
    }

    log(`  ${bold(chain.label)}  ${minDelay !== null ? dim(`(TimelockController, min delay ${minDelay.split(/\s+/)[0]}s)`) : ''}`);
    for (const call of calls) log(`    ${call.what}`);
    for (const file of written) log(dim(`    -> ${path.relative(process.cwd(), file)}`));
  }

  pendingAdminCalls.clear();
  log(
    yellow(
      '\n  Execute these through the administrator (Safe Transaction Builder: import the file), then re-run\n' +
        '  the same command. Proposals start their 2-day clock only once executed on chain.\n',
    ),
  );
  return true;
}

/** Parse a multi-value `cast call` result: one value per line, decimals annotated like `5 [5e0]`. */
function tuple(output) {
  if (!output) return [];
  return output.split('\n').map((line) => line.trim().split(/\s+/)[0]);
}

/** The latest block timestamp on `chain`, which is the clock the token's delay is measured against. */
function chainTime(chain) {
  const { url } = rpcUrlFor(chain, process.env);
  try {
    return Number(cast(['block', 'latest', '--field', 'timestamp', '--rpc-url', url]));
  } catch {
    return 0;
  }
}

/** A proposal's ready time, in UTC. */
const when = (timestamp) => `${new Date(timestamp * 1000).toISOString().replace('T', ' ').slice(0, 16)} UTC`;

/** Report what is still waiting on CONFIG_DELAY, record what exists, and exit cleanly. */
function waitingForDelay(sides, config) {
  const readyAt = Math.max(
    ...sides.flatMap((side) => {
      const s = inspect(side, config);
      return [s.registered ? 0 : s.chainReadyAt, s.minterSet ? 0 : s.minterReadyAt];
    }),
  );
  log(
    yellow('\n  Waiting on the token\'s 2-day configuration delay.') +
      (readyAt > 0 ? `\n  Re-run the same command after ${bold(when(readyAt))} to finish the route.\n` : '\n'),
  );
  return 0;
}

const hasCode = (chain, address) => {
  const code = read(chain, address, 'x()');
  // `cast code` is the direct question; the call above is only a fallback probe.
  try {
    const { url } = rpcUrlFor(chain, process.env);
    const out = cast(['code', address, '--rpc-url', url]);
    return out !== '0x' && out.length > 2;
  } catch {
    return code !== null;
  }
};

/** Poll for code at an address, for the moments after a deployment. */
function waitForCode(chain, address, timeoutMs = 60_000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (hasCode(chain, address)) return true;
    spawnSync(process.execPath, ['-e', 'setTimeout(()=>{},2000)'], { timeout: 4000 });
  }
  return false;
}

const evmParty = (address) => `0x${'0'.repeat(24)}${address.replace(/^0x/, '').toLowerCase()}`;

// ---------------------------------------------------------------------------
// FORGE
// ---------------------------------------------------------------------------

function predictBridge(config, chain, remote) {
  const result = spawnSync('forge', ['script', FORGE_SCRIPT, '--sig', 'predict()', '--json'], {
    cwd: EVM_ROOT,
    encoding: 'utf8',
    env: castEnv(config, remote, chain),
    maxBuffer: 64 * 1024 * 1024,
  });
  if (result.status !== 0) {
    throw new DeployError(`forge predict failed for ${chain.label}:\n${redact(result.stderr || result.stdout)}`);
  }
  for (const line of result.stdout.split('\n')) {
    if (!line.startsWith('{')) continue;
    try {
      const parsed = JSON.parse(line);
      if (parsed?.returns?.bridge?.value) return parsed.returns.bridge.value;
    } catch {
      /* not the line we want */
    }
  }
  throw new DeployError(`could not read the predicted bridge address for ${chain.label}`);
}

function deployBridge(config, chain, remote, options) {
  const { url } = rpcUrlFor(chain, process.env);
  const args = [
    'script',
    FORGE_SCRIPT,
    '--sig',
    'run()',
    '--rpc-url',
    url,
    '--account',
    config.keystoreAccount,
    '--broadcast',
  ];

  if (options.verify) {
    const verifierUrl = verifierUrlFor(chain, process.env);
    const apiKey = process.env.ETHERSCAN_API_KEY;
    if (verifierUrl) {
      args.push('--verify', '--verifier-url', verifierUrl);
    } else if (chain.verifier === 'etherscan' && apiKey) {
      args.push('--verify');
    }
  }

  // forge picks its own nonce from the endpoint. Make sure the endpoint has caught up with
  // whatever this script sent a moment ago, or it reuses one and the node refuses it.
  waitForNonce(chain, config.adminAddress, nonceOf(chain, config.adminAddress));

  const result = spawnSync('forge', args, {
    cwd: EVM_ROOT,
    stdio: 'inherit',
    env: castEnv(config, remote, chain),
  });
  return result.status === 0;
}

// ---------------------------------------------------------------------------
// THE ROUTE
// ---------------------------------------------------------------------------

/** Everything this script needs to know about one side, read from its chain. */
function inspect(side, config) {
  const { chain, remote, token } = side;
  const tokenDeployed = hasCode(chain, token);
  // Every read below decides whether to send an irreversible transaction, so a failed read is fatal:
  // treating an RPC hiccup as "nothing pending" would let the script replace someone else's proposal.
  const must = (value, what) => {
    if (value === null || value === undefined || value === '') {
      throw new DeployError(
        `${chain.label}: could not read ${what} from the token at ${token}. Refusing to plan from partial ` +
          'state -- an RPC failure, or a token without delayed configuration. Re-run when reads succeed.',
      );
    }
    return value;
  };
  const admin = tokenDeployed ? must(read(chain, token, 'defaultAdmin()(address)'), 'defaultAdmin') : null;
  const chainType = tokenDeployed
    ? Number(must(read(chain, token, 'getChainType(uint64)(uint8)', [remote.chainId]), 'getChainType'))
    : -1;
  const minter = tokenDeployed ? must(read(chain, token, 'getBridgeMinter()(address)'), 'getBridgeMinter') : null;
  const [pendingChainType, chainReadyAt] = tokenDeployed
    ? tuple(
        must(read(chain, token, 'getPendingChain(uint64)(uint8,uint48,uint48)', [remote.chainId]), 'getPendingChain'),
      )
    : [0, 0];
  const [pendingMinter, minterReadyAt] = tokenDeployed
    ? tuple(must(read(chain, token, 'getPendingBridgeMinter()(address,uint48,uint48)'), 'getPendingBridgeMinter'))
    : [null, 0];
  const now = tokenDeployed ? chainTime(chain) : 0;
  const minterProposed = String(pendingMinter ?? '').toLowerCase() === side.predicted.toLowerCase();
  const bridgeDeployed = hasCode(chain, side.predicted);
  const counterpart = bridgeDeployed
    ? read(chain, side.predicted, 'counterpartBridge()(bytes32)')
    : null;
  const factory = hasCode(chain, CREATE2_FACTORY);

  return {
    tokenDeployed,
    adminMatches: (admin ?? '').toLowerCase() === config.admin.toLowerCase(),
    admin,
    registered: chainType === CHAIN_TYPE_EVM,
    chainType,
    minter,
    minterSet: (minter ?? '').toLowerCase() === side.predicted.toLowerCase(),
    otherMinterLive: minter && !/^0x0+$/.test(minter) && minter.toLowerCase() !== side.predicted.toLowerCase() ? minter : null,
    chainProposed: Number(chainReadyAt) > 0,
    pendingChainType: Number(pendingChainType),
    chainReadyAt: Number(chainReadyAt),
    chainReady: Number(chainReadyAt) > 0 && now >= Number(chainReadyAt),
    minterProposed,
    otherMinterPending: Boolean(pendingMinter && !/^0x0+$/.test(pendingMinter) && !minterProposed) ? pendingMinter : null,
    minterReadyAt: Number(minterReadyAt),
    minterReady: minterProposed && now >= Number(minterReadyAt),
    bridgeDeployed,
    paired: Boolean(counterpart && !/^0x0+$/.test(counterpart)),
    counterpart,
    factory,
  };
}

function printSide(side) {
  const { chain, state, predicted } = side;
  const mark = (ok, yes, no) => (ok ? green(yes) : yellow(no));
  log(`\n  ${bold(chain.label)} ${dim(`chainId ${chain.chainId}`)}`);
  log(`    bridge will be   ${predicted}`);
  log(`    CREATE2 factory  ${mark(state.factory, 'present', 'MISSING')}`);
  log(`    token            ${mark(state.tokenDeployed, 'deployed', 'NOT DEPLOYED')}`);
  log(`    token admin      ${mark(state.adminMatches, 'ours', `NOT ours (${state.admin})`)}`);
  log(
    `    chain registered ${
      state.registered
        ? green('yes')
        : state.chainType > 0
          ? red(`type ${state.chainType}, not EVM`)
          : state.chainProposed
            ? state.chainReady
              ? cyan('proposed, ready to activate')
              : yellow(`proposed, ready ${when(state.chainReadyAt)}`)
            : yellow('no -- will propose')
    }`,
  );
  log(`    bridge           ${state.bridgeDeployed ? green('deployed') : dim('to deploy')}`);
  log(
    `    counterpart      ${state.paired ? green('paired') : dim('to pair')}${state.paired ? dim(` ${state.counterpart}`) : ''}`,
  );
  log(
    `    bridge minter    ${
      state.minterSet
        ? green('set')
        : state.minterProposed
          ? state.minterReady
            ? cyan('proposed, ready to activate')
            : yellow(`proposed, ready ${when(state.minterReadyAt)}`)
          : dim(`to propose (now ${state.minter})`)
    }`,
  );
}

// ---------------------------------------------------------------------------
// RECORD
// ---------------------------------------------------------------------------

function recordBridges(config, sides) {
  let record = {};
  try {
    record = JSON.parse(fs.readFileSync(RECORD_PATH, 'utf8'));
  } catch {
    /* first run */
  }

  for (const side of sides) {
    const bucket = (record[side.token] ||= {});
    const bridges = (bucket.bridges ||= {});
    bridges[side.chain.key] = {
      chainId: side.chain.chainId,
      label: side.chain.label,
      bridge: side.predicted,
      counterpartChainId: side.remote.chainId,
      explorer: `${side.chain.explorer}/address/${side.predicted}`,
      validators: { groupA: config.groupA, groupB: config.groupB, quorumA: config.quorumA, quorumB: config.quorumB },
      salt: config.salt,
    };
  }

  fs.writeFileSync(RECORD_PATH, `${JSON.stringify(record, null, 2)}\n`);
  log(dim(`\n  recorded in ${path.relative(process.cwd(), RECORD_PATH)}`));
}

// ---------------------------------------------------------------------------
// CLI
// ---------------------------------------------------------------------------

const USAGE = `
${bold('Deploy and pair an InterledgerBridge route')}

  node deploy/deploy-bridge.js [options] <chainA> <chainB> [testnet|mainnet]

${bold('What it does, in order')}  ${dim('(two runs, at least 2 days apart)')}
  run 1  token.proposeChain(counterpart, EVM)      on each chain   ${dim('(starts the 2-day clock)')}
         token.proposeBridgeMinter(bridge)         on each chain   ${dim('(predicted address)')}
         deploy the bridge                          on each chain
  run 2  token.activateChain(counterpart)          on each chain   ${dim('(permanent)')}
         bridge.setCounterpart(remote bridge, remote token)        ${dim('(ONE SHOT)')}
         token.activateBridgeMinter()              on each chain

  Nothing is paired until both bridges exist and their addresses have been read back from
  their own chains. Every step is skipped if the chain shows it already done, so the second
  run is the same command as the first.

${bold('Options')}
  --dry-run       Inspect and plan, write nothing.
  --verify        Verify the bridge source on each explorer.
  --replace-minter  Allow appointing this bridge on a token whose minter is another, live bridge.
                  That retires the other route; drain it first.
  --yes, -y       Do not ask for confirmation. Required when stdin is not a terminal.
  --env-file P    Read configuration from P instead of deploy/.env.
  --help, -h      This message.

${bold('Configuration')}
  BRIDGE_SALT     Free-form string, hashed to the CREATE2 salt.
  XFN_ADMIN      Token administrator; must match defaultAdmin() on both chains.
  XFN_TOKEN      Deployed FortisNetToken address.
  XFN_TOKEN_<CHAIN>  Per-chain override, e.g. XFN_TOKEN_ETHEREUM. Needed for the genesis
                  chain, whose token is at a different address from the zero-supply chains.
  VALIDATORS_A    Comma-separated group A addresses.  QUORUM_A
  VALIDATORS_B    Comma-separated group B addresses.  QUORUM_B
                  No address may appear in both groups: a mint needs a quorum from each.
  XFN_KEYSTORE_ACCOUNT     The account that pays gas and sends transactions. If it is XFN_ADMIN (an EOA
                  admin, e.g. on a testnet), everything is sent. Otherwise administrator-only calls
                  are written to deploy/admin-calls/ as Safe Transaction Builder batches, wrapped
                  for a TimelockController admin, and the run stops until they are executed.
  EMERGENCY_SAFE  Optional. A Safe that acts in one transaction. The script hands it the token's
                  BRIDGE_MINTER_PAUSE_ROLE and the bridge's GUARDIAN_ROLE and revokes both from the
                  administrator. Without it the script warns that only the administrator can cancel.
  ADMIN_SAFE      Optional. The Safe that proposes to a Timelock administrator; recorded in batches.
`;

function parseArgs(argv) {
  const options = {
    chains: [],
    network: null,
    dryRun: false,
    verify: false,
    yes: false,
    help: false,
    envFile: null,
    replaceMinter: false,
  };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    switch (arg) {
      case '--dry-run': options.dryRun = true; break;
      case '--verify': options.verify = true; break;
      case '--replace-minter': options.replaceMinter = true; break;
      case '--yes': case '-y': options.yes = true; break;
      case '--help': case '-h': options.help = true; break;
      case 'testnet': case '--testnet': options.network = 'testnet'; break;
      case 'mainnet': case '--mainnet': options.network = 'mainnet'; break;
      case '--env-file':
        options.envFile = argv[++i];
        if (!options.envFile) throw new DeployError('--env-file needs a path');
        break;
      default: {
        if (arg.startsWith('-')) throw new DeployError(`Unknown option: ${arg}\nRun with --help.`);
        const chain = resolveChain(arg);
        if (!chain) throw new DeployError(`Unknown chain: ${arg}\nKnown: ${Object.keys(CHAINS).join(', ')}`);
        options.chains.push(chain);
      }
    }
  }
  return options;
}

async function confirm(question) {
  const rl = readline.createInterface({ input: process.stdin, output: process.stdout });
  try {
    return /^y(es)?$/i.test((await rl.question(`${question} `)).trim());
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
  const envFile = candidates.find((candidate) => fs.existsSync(candidate)) ?? candidates[0];
  loadEnvFile(envFile);

  if (options.chains.length !== 2) {
    throw new DeployError('Name exactly two chains: a bridge is a pair.\nRun with --help.');
  }

  const [first, second] = options.network
    ? options.chains.map((chain) => {
        const moved = chainOnNetwork(chain, options.network);
        if (!moved) throw new DeployError(`${chain.label} has no ${options.network} counterpart.`);
        return moved;
      })
    : options.chains;

  if (first.chainId === second.chainId) throw new DeployError('A bridge needs two different chains.');
  if (first.network !== second.network) {
    throw new DeployError(
      `Refusing to pair ${first.network} with ${second.network} (${first.key}, ${second.key}). ` +
        'A route joins two chains of the same network.',
    );
  }

  const config = readConfig(process.env);

  // Each side's remote is the other. The bridge's address depends on it, so predict per side.
  const sides = [
    { chain: first, remote: second },
    { chain: second, remote: first },
  ];
  for (const side of sides) {
    side.token = tokenFor(side.chain);
    side.predicted = predictBridge(config, side.chain, side.remote);
  }

  heading('Route');
  for (const side of sides) log(`  token        ${side.token}  ${dim(`on ${side.chain.label}`)}`);
  log(`  admin        ${config.admin}`);
  log(`  salt         "${config.salt}"`);
  log(`  group A      ${config.groupA.join(', ')}  ${dim(`quorum ${config.quorumA}`)}`);
  log(`  group B      ${config.groupB.join(', ')}  ${dim(`quorum ${config.quorumB}`)}`);
  log(
    `  ${dim('The two bridges have different addresses on purpose: remoteChainId is a constructor')}\n` +
      `  ${dim('argument, so each side has its own creation code.')}`,
  );

  heading('Preflight');
  for (const side of sides) {
    side.state = inspect(side, config);
    printSide(side);
  }

  const blockers = [];
  for (const side of sides) {
    const { chain, state } = side;
    if (!state.factory) blockers.push(`${chain.label}: the CREATE2 factory is not deployed`);
    if (!state.tokenDeployed) blockers.push(`${chain.label}: the token is not deployed at ${side.token}`);
    if (state.chainProposed && state.pendingChainType !== CHAIN_TYPE_EVM) {
      blockers.push(
        `${chain.label}: the counterpart has a pending proposal as chain type ${state.pendingChainType}, ` +
          'not EVM. Cancel it with cancelChainProposal before building this route.',
      );
    }
    if (state.otherMinterLive && !options.replaceMinter) {
      blockers.push(
        `${chain.label}: another bridge (${state.otherMinterLive}) is the live minter. Appointing this route's ` +
          'bridge would retire it and strand its in-flight transfers. Drain that route first, then pass ' +
          '--replace-minter if replacing it is intended.',
      );
    }
    if (!state.minterSet && state.otherMinterPending) {
      blockers.push(
        `${chain.label}: another bridge minter (${state.otherMinterPending}) is already proposed. Proposing ` +
          "this route's bridge would silently replace it; cancel it with cancelBridgeMinterProposal first.",
      );
    }
    if (state.tokenDeployed && !state.adminMatches) {
      blockers.push(`${chain.label}: the token's admin is ${state.admin}, not ${config.admin}`);
    }
    if (state.chainType > 0 && !state.registered) {
      blockers.push(
        `${chain.label}: the counterpart is registered as chain type ${state.chainType}, not EVM, and ` +
          'registration is permanent -- this route cannot be built on this token',
      );
    }
    if (state.paired) {
      const expected = evmParty(side.remote === sides[0].remote ? sides[1].predicted : sides[0].predicted);
      const other = side === sides[0] ? sides[1] : sides[0];
      if (state.counterpart.toLowerCase() !== evmParty(other.predicted).toLowerCase()) {
        blockers.push(
          `${chain.label}: already paired with ${state.counterpart}, which is not ${evmParty(other.predicted)}. ` +
            'Pairing is immutable, so this bridge cannot join this route.',
        );
      }
    }
  }

  if (blockers.length) {
    throw new DeployError(`Cannot proceed:\n${blockers.map((b) => `  - ${b}`).join('\n')}`);
  }

  const todo = [];
  for (const side of sides) {
    const s = side.state;
    if (!s.registered && !s.chainProposed) todo.push(`propose chain ${side.remote.chainId} on ${side.chain.label}'s token`);
    if (!s.minterSet && !s.minterProposed) todo.push(`propose the bridge as minter on ${side.chain.label}`);
    if (!s.bridgeDeployed) todo.push(`deploy the bridge on ${side.chain.label}`);
  }
  for (const side of sides) {
    const s = side.state;
    if (!s.registered) {
      todo.push(`activate chain ${side.remote.chainId} on ${side.chain.label} (${s.chainReady ? 'ready' : 'after the 2-day delay'})`);
    }
    if (!s.paired) todo.push(`pair ${side.chain.label}'s bridge (immutable, once both chains are active)`);
    if (!s.minterSet) {
      todo.push(`activate the minter on ${side.chain.label} (${s.minterReady ? 'ready' : 'after the 2-day delay'})`);
    }
  }

  if (todo.length === 0) {
    log(green('\n  This route is already deployed and paired.'));
    if (handOffEmergencyRoles(sides, config, options)) return 0;
    if (!options.dryRun) recordBridges(config, sides);
    return 0;
  }

  heading('Plan');
  for (const step of todo) log(`  - ${step}`);

  if (options.dryRun) {
    log(yellow('\n  Dry run: nothing was sent.\n'));
    return 0;
  }

  if (!options.yes) {
    if (!process.stdin.isTTY) throw new DeployError('stdin is not a terminal; re-run with --yes.');
    log(
      `\n  ${bold(red('Registering a chain and pairing a bridge cannot be undone.'))}\n` +
        `  About to send ${bold(String(todo.length))} transactions across two chains.`,
    );
    if (!(await confirm('  Type "yes" to continue:'))) {
      log('\n  Aborted. Nothing was sent.\n');
      return 1;
    }
  }

  // --- 1: proposals and deployment, per chain -------------------------------
  // Both proposals go out before anything else so their two-day clocks start together. The minter
  // is proposed at the bridge's predicted address; the token checks for code only at activation.
  for (const side of sides) {
    heading(`${side.chain.label}`);
    if (side.state.registered) {
      log(dim('    counterpart chain already registered'));
    } else if (side.state.chainProposed) {
      log(dim('    counterpart chain already proposed'));
    } else {
      adminCall(
        side.chain,
        config,
        side.token,
        'proposeChain(uint64,uint8)',
        [side.remote.chainId, CHAIN_TYPE_EVM],
        `proposeChain(${side.remote.chainId}, EVM) -- activates in 2 days, then permanent`,
      );
    }

    if (side.state.minterSet) {
      log(dim('    bridge already the minter'));
    } else if (side.state.minterProposed) {
      log(dim('    bridge already proposed as minter'));
    } else {
      adminCall(
        side.chain,
        config,
        side.token,
        'proposeBridgeMinter(address)',
        [side.predicted],
        `proposeBridgeMinter(${side.predicted}) -- activates in 2 days`,
      );
    }

    if (!side.state.bridgeDeployed) {
      if (!deployBridge(config, side.chain, side.remote, options)) {
        // forge exits non-zero when verification fails after a good deploy, and an endpoint can
        // lag a block behind the transaction it just mined. Give the chain a moment before
        // concluding anything: "did not deploy" and "deployed but unverified" are very different.
        if (!waitForCode(side.chain, side.predicted)) {
          throw new DeployError(
            `the bridge did not deploy on ${side.chain.label}. Nothing irreversible was done for ` +
              'this chain beyond the proposals, which can be cancelled; re-run to try again.',
          );
        }
        log(yellow('    deployed, but forge reported a failure -- almost always verification.'));
      }
    } else {
      log(dim('    bridge already deployed'));
    }
  }

  if (flushAdminCalls(config, 'proposals')) return 0;

  // --- 2: activate the chains whose delay has passed --------------------------
  heading('Chain registration');
  for (const side of sides) {
    side.state = inspect(side, config);
    if (side.state.registered) {
      log(dim(`  ${side.chain.label}: already registered`));
    } else if (side.state.chainReady) {
      log(`  ${side.chain.label}`);
      send(side.chain, config, side.token, 'activateChain(uint64)', [side.remote.chainId], `activateChain(${side.remote.chainId}) -- permanent`);
      side.state = inspect(side, config);
    } else {
      log(yellow(`  ${side.chain.label}: proposed, ready ${when(side.state.chainReadyAt)}`));
    }
  }

  if (!sides.every((side) => side.state.registered)) {
    return waitingForDelay(sides, config);
  }

  // --- 3: pair, only once both ends are on their chains --------------------
  heading('Pairing');
  for (const side of sides) {
    if (!hasCode(side.chain, side.predicted)) {
      throw new DeployError(
        `${side.chain.label}: no code at ${side.predicted}. Refusing to pair against a bridge that is not there.`,
      );
    }
  }
  log(dim('  both bridges confirmed on their own chains'));

  for (const side of sides) {
    const other = side === sides[0] ? sides[1] : sides[0];
    if (side.state.paired) {
      log(dim(`  ${side.chain.label}: already paired`));
      continue;
    }
    log(`  ${side.chain.label}`);
    adminCall(
      side.chain,
      config,
      side.predicted,
      'setCounterpart(bytes32,bytes32)',
      [evmParty(other.predicted), evmParty(other.token)],
      `setCounterpart(${other.chain.label} bridge, token) -- immutable`,
    );
  }

  const pairingPending = flushAdminCalls(config, 'pairing');

  // --- 4: minting authority ------------------------------------------------
  heading('Bridge minter');
  for (const side of sides) {
    side.state = inspect(side, config);
    if (side.state.minterSet) {
      log(dim(`  ${side.chain.label}: already set`));
    } else if (side.state.minterReady) {
      log(`  ${side.chain.label}`);
      send(side.chain, config, side.token, 'activateBridgeMinter()', [], 'activateBridgeMinter()');
    } else {
      log(yellow(`  ${side.chain.label}: proposed, ready ${when(side.state.minterReadyAt)}`));
    }
  }
  if (!sides.every((side) => inspect(side, config).minterSet)) {
    return waitingForDelay(sides, config);
  }
  if (pairingPending) return 0;

  // --- 5: emergency roles off the administrator ----------------------------
  if (handOffEmergencyRoles(sides, config, options)) return 0;

  // --- confirm what the chains now say -------------------------------------
  heading('Result');
  let ok = true;
  for (const side of sides) {
    const state = inspect(side, config);
    const line = [
      state.bridgeDeployed ? green('deployed') : red('missing'),
      state.registered ? green('registered') : red('unregistered'),
      state.paired ? green('paired') : red('unpaired'),
      state.minterSet ? green('minter') : red('no minter'),
    ].join(' · ');
    log(`  ${bold(side.chain.label.padEnd(18))} ${side.predicted}`);
    log(`    ${line}`);
    log(`    ${side.chain.explorer}/address/${side.predicted}`);
    if (!(state.bridgeDeployed && state.registered && state.paired && state.minterSet)) ok = false;
  }

  recordBridges(config, sides);

  if (ok) {
    log(
      green('\n  The route is live.') +
        '\n  Point the oracle at it: CHAIN_A_BRIDGE / CHAIN_B_BRIDGE in web/.env. Supply comes only from' +
        '\n  the genesis mint, so fund a test account from the genesis chain before expecting a transfer.\n',
    );
  } else {
    log(yellow('\n  Some steps did not complete. Re-run to continue from here.\n'));
  }
  return ok ? 0 : 1;
}

main()
  .then((code) => process.exit(code))
  .catch((error) => {
    if (error instanceof DeployError) console.error(`\n${red('error:')} ${redact(error.message)}\n`);
    else console.error(`\n${red('error:')} ${redact(error?.stack || error)}\n`);
    process.exit(1);
  });
