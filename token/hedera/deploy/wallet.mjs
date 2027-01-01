#!/usr/bin/env node
// Makes the account that deploys XFN on Hedera and is its first administrator, and keeps it in deploy/.env.
//
//   node deploy/wallet.mjs          Make the account, write deploy/.env and show its address
//   node deploy/wallet.mjs --show   Show the address of the account that is there
//
// The file holds the account's private key and the 24 words it comes from. Only its owner can read it, it is not
// part of the repository, and this script never overwrites one that exists. Neither the key nor the words are
// ever printed.
//
// On Hedera an account exists once HBAR has been sent to its address. So send HBAR to the address this shows, and
// the network makes the account. A wallet such as HashPack or MetaMask imports it by the private key; the words
// give the same key only in a wallet that uses Ethereum's path, m/44'/60'/0'/0/0.
import fs from 'node:fs';
import path from 'node:path';
import { HDNodeWallet, Mnemonic, Wallet, randomBytes } from 'ethers';

export const WORDS_NAME = 'XFN_DEPLOYER_MNEMONIC';
export const KEY_NAME = 'XFN_DEPLOYER_KEY';
export const ENV_FILE = path.resolve(import.meta.dirname, '.env');

export class WalletError extends Error {}

const valueOf = (text, name) => text.match(new RegExp(`^${name}=(.*)$`, 'm'))?.[1].trim().replace(/^"(.*)"$/, '$1');

/** The account in the file: its key and address. Undefined if there is no file. */
export function readWallet(file = ENV_FILE) {
  if (!fs.existsSync(file)) return undefined;
  const text = fs.readFileSync(file, 'utf8');
  const [key, words] = [valueOf(text, KEY_NAME), valueOf(text, WORDS_NAME)];
  if (!key) throw new WalletError(`${file} has no ${KEY_NAME}`);
  let wallet;
  try { wallet = new Wallet(key); } catch { throw new WalletError(`${KEY_NAME} in ${file} is not a private key`); }
  if (words) {
    let fromWords;
    try { fromWords = HDNodeWallet.fromPhrase(words).address; } catch { throw new WalletError(`${WORDS_NAME} in ${file} is not a valid phrase`); }
    if (fromWords !== wallet.address) throw new WalletError(`${WORDS_NAME} and ${KEY_NAME} in ${file} are different accounts`);
  }
  return { key: wallet.privateKey, address: wallet.address };
}

/** Writes a new account to the file, for its owner alone. Refuses if the file exists. Returns the address. */
export function makeWallet(file = ENV_FILE) {
  if (fs.existsSync(file)) throw new WalletError(`${file} exists already. Nothing was changed.`);
  const wallet = HDNodeWallet.fromMnemonic(Mnemonic.fromEntropy(randomBytes(32)));
  const text = [
    '# The account that deploys XFN on Hedera and is its first administrator. Keep this file secret and backed up.',
    `# Address: ${wallet.address}`,
    `${WORDS_NAME}="${wallet.mnemonic.phrase}"`,
    `${KEY_NAME}=${wallet.privateKey}`,
    '',
  ].join('\n');
  // "wx" fails if the file appeared meanwhile, so nothing is ever overwritten.
  fs.writeFileSync(file, text, { mode: 0o600, flag: 'wx' });
  return wallet.address;
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) {
  try {
    if (process.argv.includes('--show')) {
      const wallet = readWallet();
      if (!wallet) throw new WalletError(`There is no ${ENV_FILE}. Make it with: node deploy/wallet.mjs`);
      console.log(wallet.address);
    } else {
      const address = makeWallet();
      console.log(`Made ${ENV_FILE}\n\nAddress  ${address}\n\nSend HBAR to this address: that creates its account on Hedera.\n`
        + 'Then run the plan, which shows how much the deployment needs: node deploy/deploy.mjs controller testnet');
    }
  } catch (error) {
    console.error(error instanceof WalletError ? `Stopped: ${error.message}` : error);
    process.exitCode = 1;
  }
}
