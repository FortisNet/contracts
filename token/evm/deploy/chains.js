'use strict';

/**
 * Chain registry for the deterministic XFN deployment.
 *
 * Every entry is a chain `script/DeployFortisNetToken.s.sol` can be broadcast to. Nothing here
 * affects the deployed address: CREATE2 derives it from the factory, the salt and the creation code
 * alone, so adding a chain is an operational change, not a change to what gets deployed. What the
 * entries do control is where the script points and how `deploy.js` reports on a chain before it
 * spends anything.
 *
 * Two fields deserve a note:
 *
 * - `counterpart` pairs each chain with the same chain on the other network, which is what lets
 *   `deploy.js base testnet` mean Base Sepolia rather than silently meaning Base.
 * - `defaultRpc` is a public endpoint, kept so `--dry-run` and the preflight work without
 *   configuration. Public endpoints rate-limit and occasionally serve stale state. Set the
 *   `<envPrefix>_RPC_URL` variable to a private endpoint before broadcasting anything real.
 * - `gasLimitHint` is shown when a chain's latest block turns out to be too small to hold this
 *   deployment (~6.5M gas of limit). The preflight reads the live limit rather than trusting a number
 *   written down here, because those change; the hint only says what to do about it. HyperEVM is
 *   the chain that needs one: its 1-second "small" blocks are capped well below what a contract
 *   this size takes, and a deployer has to opt into 1-minute "big" blocks first.
 *
 * These contracts target Cancun-and-later chains (see `foundry.toml`). Confirm a chain's EVM
 * version before adding it here; several L2s and sidechains lag mainnet.
 */

/** @type {Record<string, object>} */
const CHAINS = {
  // ---------------------------------------------------------------- mainnets
  ethereum: {
    label: 'Ethereum',
    chainId: 1,
    currency: 'ETH',
    network: 'mainnet',
    envPrefix: 'ETHEREUM',
    defaultRpc: 'https://ethereum-rpc.publicnode.com',
    explorer: 'https://etherscan.io',
    verifier: 'etherscan',
    counterpart: 'sepolia',
    aliases: ['eth', 'l1'],
  },
  bnb: {
    label: 'BNB Smart Chain',
    chainId: 56,
    currency: 'BNB',
    network: 'mainnet',
    envPrefix: 'BNB',
    defaultRpc: 'https://bsc-dataseed.bnbchain.org',
    explorer: 'https://bscscan.com',
    verifier: 'etherscan',
    counterpart: 'bnb-testnet',
    aliases: ['bsc', 'binance'],
  },
  base: {
    label: 'Base',
    chainId: 8453,
    currency: 'ETH',
    network: 'mainnet',
    envPrefix: 'BASE',
    defaultRpc: 'https://mainnet.base.org',
    explorer: 'https://basescan.org',
    verifier: 'etherscan',
    counterpart: 'base-sepolia',
    aliases: [],
  },
  avalanche: {
    label: 'Avalanche C-Chain',
    chainId: 43114,
    currency: 'AVAX',
    network: 'mainnet',
    envPrefix: 'AVALANCHE',
    defaultRpc: 'https://api.avax.network/ext/bc/C/rpc',
    explorer: 'https://snowtrace.io',
    // Snowtrace is run by Routescan, whose Etherscan-compatible verifier is free and needs no real key.
    verifier: 'routescan',
    verifierApiUrl: 'https://api.routescan.io/v2/network/mainnet/evm/43114/etherscan',
    counterpart: 'fuji',
    aliases: ['avax', 'c-chain'],
  },
  robinhood: {
    // Arbitrum Orbit L2; ETH for gas. Details from docs.robinhood.com/chain/connecting, and the chain
    // ID, CREATE2 factory and explorer API checked live. The public RPC is rate-limited; set
    // ROBINHOOD_RPC_URL to a provider endpoint (e.g. Alchemy) before broadcasting.
    label: 'Robinhood Chain',
    chainId: 4663,
    currency: 'ETH',
    network: 'mainnet',
    envPrefix: 'ROBINHOOD',
    defaultRpc: 'https://rpc.mainnet.chain.robinhood.com',
    explorer: 'https://robinhoodchain.blockscout.com',
    // Verified through Sourcify (free, supports chain 4663), which this Blockscout explorer displays.
    // Its own API sits behind a Cloudflare challenge that rejects non-browser clients such as forge.
    verifier: 'sourcify',
    counterpart: 'robinhood-testnet',
    aliases: ['hood', 'rh'],
  },
  hyperliquid: {
    label: 'Hyperliquid (HyperEVM)',
    chainId: 999,
    currency: 'HYPE',
    network: 'mainnet',
    envPrefix: 'HYPERLIQUID',
    defaultRpc: 'https://rpc.hyperliquid.xyz/evm',
    explorer: 'https://hyperevmscan.io',
    // hyperevmscan is Etherscan-built; Etherscan v2 accepts a paid key for chain 999.
    verifier: 'etherscan',
    // Small 1-second blocks hold ~2-3M gas; this deployment needs ~6.5M, so it only fits in the
    // 30M-gas 1-minute big blocks. Big blocks are opted into per address, and the preflight checks
    // the deployer's flag with `eth_usingBigBlocks` before broadcasting anything.
    bigBlocks: true,
    gasLimitHint:
      'HyperEVM alternates small 1-second blocks with big 1-minute blocks, and only the big ones ' +
      'are large enough for this contract. Opt the deployer into them with the `evmUserModify` ' +
      'action (`usingBigBlocks: true`), e.g. with the official SDK: Python ' +
      '`Exchange(...).use_big_blocks(True)` or TypeScript `evmUserModify({ usingBigBlocks: true })`. ' +
      'The address must already exist on HyperCore (have received funds there) for the action to be ' +
      'accepted.',
    counterpart: 'hyperliquid-testnet',
    aliases: ['hype', 'hyperevm'],
  },

  // ---------------------------------------------------------------- testnets
  sepolia: {
    label: 'Ethereum Sepolia',
    chainId: 11155111,
    currency: 'ETH',
    network: 'testnet',
    envPrefix: 'SEPOLIA',
    defaultRpc: 'https://ethereum-sepolia-rpc.publicnode.com',
    explorer: 'https://sepolia.etherscan.io',
    verifier: 'etherscan',
    counterpart: 'ethereum',
    aliases: ['ethereum-testnet'],
  },
  'bnb-testnet': {
    label: 'BNB Smart Chain Testnet',
    chainId: 97,
    currency: 'tBNB',
    network: 'testnet',
    envPrefix: 'BNB_TESTNET',
    defaultRpc: 'https://bsc-testnet-rpc.publicnode.com',
    explorer: 'https://testnet.bscscan.com',
    verifier: 'etherscan',
    counterpart: 'bnb',
    aliases: ['bsc-testnet'],
  },
  'base-sepolia': {
    label: 'Base Sepolia',
    chainId: 84532,
    currency: 'ETH',
    network: 'testnet',
    envPrefix: 'BASE_SEPOLIA',
    defaultRpc: 'https://sepolia.base.org',
    explorer: 'https://sepolia.basescan.org',
    verifier: 'etherscan',
    counterpart: 'base',
    aliases: ['base-testnet'],
  },
  fuji: {
    label: 'Avalanche Fuji',
    chainId: 43113,
    currency: 'AVAX',
    network: 'testnet',
    envPrefix: 'AVALANCHE_FUJI',
    defaultRpc: 'https://api.avax-test.network/ext/bc/C/rpc',
    explorer: 'https://testnet.snowtrace.io',
    verifier: 'routescan',
    verifierApiUrl: 'https://api.routescan.io/v2/network/testnet/evm/43113/etherscan',
    counterpart: 'avalanche',
    aliases: ['avalanche-testnet', 'avax-testnet'],
  },
  'robinhood-testnet': {
    label: 'Robinhood Chain Testnet',
    chainId: 46630,
    currency: 'ETH',
    network: 'testnet',
    envPrefix: 'ROBINHOOD_TESTNET',
    defaultRpc: 'https://rpc.testnet.chain.robinhood.com',
    explorer: 'https://explorer.testnet.chain.robinhood.com',
    verifier: 'sourcify',
    counterpart: 'robinhood',
    aliases: ['hood-testnet', 'rh-testnet'],
  },
  'hyperliquid-testnet': {
    label: 'Hyperliquid Testnet (HyperEVM)',
    chainId: 998,
    currency: 'HYPE',
    network: 'testnet',
    envPrefix: 'HYPERLIQUID_TESTNET',
    defaultRpc: 'https://rpc.hyperliquid-testnet.xyz/evm',
    explorer: 'https://testnet.purrsec.com',
    // Sourcify supports chain 998 without a key.
    verifier: 'sourcify',
    // Small 1-second blocks hold ~2-3M gas; this deployment needs ~6.5M, so it only fits in the
    // 30M-gas 1-minute big blocks. Big blocks are opted into per address, and the preflight checks
    // the deployer's flag with `eth_usingBigBlocks` before broadcasting anything.
    bigBlocks: true,
    gasLimitHint:
      'HyperEVM alternates small 1-second blocks with big 1-minute blocks, and only the big ones ' +
      'are large enough for this contract. Opt the deployer into them with the `evmUserModify` ' +
      'action (`usingBigBlocks: true`), e.g. with the official SDK: Python ' +
      '`Exchange(...).use_big_blocks(True)` or TypeScript `evmUserModify({ usingBigBlocks: true })`. ' +
      'The address must already exist on HyperCore (have received funds there) for the action to be ' +
      'accepted.',
    counterpart: 'hyperliquid',
    aliases: ['hype-testnet', 'hyperevm-testnet'],
  },
};

// Freeze the registry so a typo in one chain's handling cannot rewrite another's RPC mid-run.
for (const [key, chain] of Object.entries(CHAINS)) {
  chain.key = key;
  Object.freeze(chain.aliases);
  Object.freeze(chain);
}
Object.freeze(CHAINS);

/** Chains deployed by default: the five production networks, in the order they are broadcast. */
const DEFAULT_MAINNETS = Object.freeze(['ethereum', 'bnb', 'base', 'avalanche', 'hyperliquid']);

/** Their testnet counterparts, same order, used by `--testnet`. */
const DEFAULT_TESTNETS = Object.freeze(['sepolia', 'bnb-testnet', 'base-sepolia', 'fuji', 'hyperliquid-testnet']);

/**
 * Resolve a chain by key or alias, case-insensitively.
 * @param {string} name
 * @returns {object|undefined}
 */
function resolveChain(name) {
  const needle = String(name).trim().toLowerCase();
  if (CHAINS[needle]) return CHAINS[needle];
  return Object.values(CHAINS).find((chain) => chain.aliases.includes(needle));
}

/**
 * The RPC endpoint for a chain: `<envPrefix>_RPC_URL` when set, otherwise the public default.
 * @param {object} chain
 * @param {NodeJS.ProcessEnv} env
 * @returns {{url: string, fromEnv: boolean}}
 */
function rpcUrlFor(chain, env) {
  const configured = env[`${chain.envPrefix}_RPC_URL`];
  if (configured && configured.trim()) return { url: configured.trim(), fromEnv: true };
  return { url: chain.defaultRpc, fromEnv: false };
}

/** A chain-specific verifier URL override, if one is configured. */
function verifierUrlFor(chain, env) {
  const configured = env[`${chain.envPrefix}_VERIFIER_URL`];
  return configured && configured.trim() ? configured.trim() : null;
}

/**
 * The same chain on `network` ('mainnet' or 'testnet'): the chain itself when it is already there,
 * otherwise its counterpart. Returns undefined if the pair is incomplete, which the caller reports
 * rather than quietly falling back to the chain it was given -- on this command line, falling back
 * would mean broadcasting to mainnet when testnet was asked for.
 */
function chainOnNetwork(chain, network) {
  if (!network || chain.network === network) return chain;
  return chain.counterpart ? CHAINS[chain.counterpart] : undefined;
}

module.exports = {
  CHAINS,
  chainOnNetwork,
  DEFAULT_MAINNETS,
  DEFAULT_TESTNETS,
  resolveChain,
  rpcUrlFor,
  verifierUrlFor,
};
