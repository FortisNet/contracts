#!/usr/bin/env node
// Makes the wallet that deploys XFN on Cardano and administers it at first, and shows its address.
//
//   node deploy/wallet.mjs           makes the wallet
//   node deploy/wallet.mjs --show    shows the address of the wallet that is there
//
// The wallet is written to .env next to this script, readable by you alone: its 24 seed words, as XFN_DEPLOYER_SEED,
// and the private key they give, as XFN_DEPLOYER_KEY. The words are what a wallet such as Eternl asks for to restore
// it, and the address shown here is its first address there. Neither the words nor the key are ever shown: open the
// file to read them. If there is a .env already, nothing is written and this stops with an error.
//
// deploy.mjs takes the wallet from .env when it is given no --key-file, and takes its address as the administrator
// when it is given no --admin.
//
// Send ada to the address before deploying: about 100 for the token and about 100 for the bridge, most of which stays
// with the scripts. deploy.mjs says how much it needs and refuses to start with less.
//
// .env is not part of the repository and must never be. Whoever has the words or the key has the wallet, and until
// the administration is handed over, the token. Keep a copy of the words somewhere safe: there is no other way back.
// A token on the main network should be handed to a multisig soon: see "Deploy" in ../README.md.
import fs from 'node:fs';
import path from 'node:path';
import { CML, credentialToAddress, generateSeedPhrase, walletFromSeed } from '@lucid-evolution/lucid';

export const SEED_NAME = 'XFN_DEPLOYER_SEED';
export const KEY_NAME = 'XFN_DEPLOYER_KEY';
export const ENV_FILE = path.resolve(import.meta.dirname, '.env');
const KEY = /^ed25519e?_sk1[a-z0-9]+$/;

/** The first account's first address and its key, as wallets derive them from seed words (CIP-1852). */
function fromWords(seed, network) {
  try {
    return walletFromSeed(seed, { addressType: 'Base', accountIndex: 0, network });
  } catch {
    throw new Error(`${SEED_NAME} must be the seed words of a wallet, 24 of them`);
  }
}

/**
 * The address a wallet pays from on a network ('Mainnet', 'Preprod' or 'Custom'). With seed words it is the address a
 * wallet shows for them, with its staking part. With a key alone it is the key's own address, without one.
 */
export function addressOf({ seed, key }, network) {
  if (seed) {
    const wallet = fromWords(seed, network);
    if (key && key !== wallet.paymentKey) throw new Error(`${KEY_NAME} is not the key of ${SEED_NAME}. Take one of them out`);
    return wallet.address;
  }
  if (!KEY.test(key ?? '')) throw new Error(`${KEY_NAME} must be a key like ed25519_sk1...`);
  return credentialToAddress(network, { type: 'Key', hash: CML.PrivateKey.from_bech32(key).to_public().hash().to_hex() });
}

/** The wallet that an environment names, or undefined if it names none. */
export const walletIn = (env) => (env[SEED_NAME] || env[KEY_NAME] ? { seed: env[SEED_NAME] || undefined, key: env[KEY_NAME] || undefined } : undefined);

/** The wallet that a .env file holds. Fails if there is no such file or no wallet in it. */
export function readWallet(file = ENV_FILE) {
  if (!fs.existsSync(file)) throw new Error(`There is no ${path.relative(process.cwd(), file)}. Make the wallet first: node deploy/wallet.mjs`);
  const value = (name) => {
    const line = fs.readFileSync(file, 'utf8').split('\n').find((text) => text.trim().startsWith(`${name}=`));
    return line?.slice(line.indexOf('=') + 1).trim().replace(/^["']|["']$/g, '') || undefined;
  };
  const wallet = walletIn({ [SEED_NAME]: value(SEED_NAME), [KEY_NAME]: value(KEY_NAME) });
  if (!wallet) throw new Error(`${path.relative(process.cwd(), file)} holds no wallet`);
  return wallet;
}

/** Writes a new wallet into a file that does not exist yet. Never touches one that does. */
export function makeWallet(file = ENV_FILE) {
  const seed = generateSeedPhrase();
  const key = fromWords(seed, 'Mainnet').paymentKey;
  const text = `# Made by deploy/wallet.mjs: the wallet that deploys XFN on Cardano. Never commit or share this file.
# The 24 words restore the wallet anywhere, for example in Eternl. The key is the one of its first address.
${SEED_NAME}="${seed}"
${KEY_NAME}=${key}
`;
  try {
    // Fails if the file is there, and is its owner's alone from the first byte.
    fs.writeFileSync(file, text, { mode: 0o600, flag: 'wx' });
  } catch (error) {
    if (error.code !== 'EEXIST') throw error;
    throw new Error(`${path.relative(process.cwd(), file)} exists already. Nothing was changed. `
      + 'To see the address of its wallet: node deploy/wallet.mjs --show. To make another wallet, move that file away first');
  }
  return { seed, key };
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) {
  try {
    const arguments_ = process.argv.slice(2);
    if (arguments_.some((argument) => argument !== '--show')) throw new Error('Usage: node deploy/wallet.mjs [--show]');
    const isShown = arguments_.includes('--show');
    const wallet = isShown ? readWallet() : makeWallet();
    const file = path.relative(process.cwd(), ENV_FILE);
    console.log(isShown ? `The wallet of ${file}:` : `A new wallet was made. Its seed words and its private key are in ${file}, readable by you alone.`);
    console.log(`
  main network   ${addressOf(wallet, 'Mainnet')}
  test network   ${addressOf(wallet, 'Preprod')}

Send ada to the address of the network you deploy on. deploy.mjs pays from this wallet and, unless told otherwise,
makes it the administrator.${wallet.seed ? ' To see it in a wallet such as Eternl, restore a wallet there from the 24 words in the file.' : ''}
Keep a copy of the words somewhere safe, and never commit ${file}.`);
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
