'use strict';

const fs = require('node:fs');
const path = require('node:path');
const child = require('node:child_process');
const { CHAINS } = require('./chains');

const project = path.resolve(__dirname, '..');
const settings = new Set([
  'XFN_KEYSTORE_ACCOUNT', 'XFN_DEPLOYER', 'XFN_SALT', 'XFN_ADMIN', 'XFN_INITIAL_SUPPLY',
  'ETHERSCAN_API_KEY', 'FOUNDRY_PROFILE', 'XFN_TOKEN', 'BRIDGE_SALT',
  'VALIDATORS_A', 'VALIDATORS_B', 'QUORUM_A', 'QUORUM_B', 'ADMIN_SAFE', 'EMERGENCY_SAFE',
]);
for (const chain of Object.values(CHAINS)) {
  settings.add(chain.envPrefix + '_RPC_URL');
  settings.add(chain.envPrefix + '_VERIFIER_URL');
  settings.add('XFN_TOKEN_' + chain.key.toUpperCase().replace(/[^A-Z0-9]/g, '_'));
}

function select(source, names) {
  return Object.fromEntries([...names].filter(k => source[k] !== undefined).map(k => [k, source[k]]));
}

function rejectSecrets(values) {
  for (const [name, value] of Object.entries(values)) {
    if (value && /(?:^|_)(?:PRIVATE_KEY|MNEMONIC|SEED_PHRASE|KEYSTORE_PASSWORD)$/i.test(name)) {
      throw new Error('Remove plaintext signing credentials from deployment settings. Use an encrypted Foundry account.');
    }
  }
}

function accountName(value) {
  if (!/^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,62}$/.test(value || '')) {
    throw new Error('Set XFN_KEYSTORE_ACCOUNT to the name of an encrypted Foundry account.');
  }
  return value;
}

function loadEnvFile(file) {
  rejectSecrets(process.env);
  if (!fs.existsSync(file)) return false;
  const stat = fs.lstatSync(file);
  if (!stat.isFile() || (stat.mode & 0o077)) throw new Error('Use a regular deployment file with mode 600.');
  const values = Object.create(null);
  for (const line of fs.readFileSync(file, 'utf8').split(/\r?\n/)) {
    if (!line.trim() || line.trimStart().startsWith('#')) continue;
    const match = /^\s*(?:export\s+)?(\w+)\s*=\s*(.*)$/.exec(line);
    if (!match) throw new Error('Invalid deployment setting.');
    const [, name, raw] = match;
    const value = raw.trim().replace(/\s+#.*$/, '').replace(/^(['"])(.*)\1$/, '$2');
    rejectSecrets({ [name]: value });
    if (!settings.has(name)) throw new Error('Unrecognised deployment setting. Check deploy/.env.example.');
    values[name] = value;
  }
  for (const [name, value] of Object.entries(values)) process.env[name] ??= value;
  return true;
}

function redact(text) {
  let result = String(text);
  for (const name of settings) {
    const value = process.env[name];
    if (value && /(?:_URL|_API_KEY)$/.test(name)) {
      result = result.replaceAll(value, '[redacted]').replaceAll(encodeURIComponent(value), '[redacted]');
    }
  }
  return result.replace(/https?:\/\/[^\s"'<>]+/gi, '[endpoint]');
}

// Foundry reads .env on its own, even with an explicit child environment.
function spawnSync(command, args, options = {}) {
  const env = select(process.env, ['HOME', 'PATH', 'TMPDIR', 'TERM', 'LANG', 'NO_COLOR']);
  const argv = [...args];
  const opts = { ...options, env };
  if (command === process.execPath && argv[0] === path.join(__dirname, 'deploy.js')) {
    rejectSecrets(process.env);
    Object.assign(env, select(process.env, settings), { XFN_INITIAL_SUPPLY: options.env.XFN_INITIAL_SUPPLY });
    return child.spawnSync(command, argv, opts);
  }
  if (command === 'cast' || command === 'forge') {
    opts.cwd = project;
    for (const dir of [project, path.resolve(project, '../../..')]) {
      if (fs.existsSync(path.join(dir, '.env'))) throw new Error('Move root .env settings to deploy/.env before running Foundry.');
    }
    if (argv.includes('--private-key') || argv.includes('--password')) throw new Error('Raw credentials are forbidden.');
    if (argv.includes('--account')) accountName(argv[argv.indexOf('--account') + 1]);
    if (command === 'forge' && argv[0] === 'script') {
      Object.assign(env, select(options.env || {}, [
        'XFN_SALT', 'XFN_ADMIN', 'XFN_INITIAL_SUPPLY', 'BRIDGE_SALT', 'XFN_TOKEN',
        'REMOTE_CHAIN_ID', 'VALIDATORS_A', 'VALIDATORS_B', 'QUORUM_A', 'QUORUM_B',
      ]));
    }
    const rpc = argv.indexOf('--rpc-url');
    if (rpc !== -1) {
      const url = argv[rpc + 1];
      if (!url) throw new Error('Missing RPC endpoint.');
      if (command === 'cast') {
        env.ETH_RPC_URL = url;
        argv.splice(rpc, 2);
      } else {
        env.XFN_DEPLOY_RPC_URL = url;
        argv[rpc + 1] = 'xfn_deployment';
      }
    }
    const verifier = argv.indexOf('--verifier-url');
    if (verifier !== -1) {
      env.VERIFIER_URL = argv[verifier + 1];
      argv.splice(verifier, 2);
    } else if (argv.includes('--verify') && process.env.ETHERSCAN_API_KEY) {
      env.ETHERSCAN_API_KEY = process.env.ETHERSCAN_API_KEY;
    }
    // Keep stdin and the terminal available for the encrypted keystore prompt.
    opts.stdio = ['inherit', 'pipe', 'pipe'];
    opts.encoding = 'utf8';
    opts.maxBuffer ??= 32 * 1024 * 1024;
  }
  const result = child.spawnSync(command, argv, opts);
  if (command === 'cast' || command === 'forge') {
    if (result.stderr) result.stderr = redact(result.stderr);
    if (result.stdout && (result.status !== 0 || options.stdio === 'inherit')) result.stdout = redact(result.stdout);
    if (options.stdio === 'inherit') {
      if (result.stdout) process.stdout.write(result.stdout);
      if (result.stderr) process.stderr.write(result.stderr);
    }
  }
  return result;
}

module.exports = { accountName, loadEnvFile, redact, spawnSync };
