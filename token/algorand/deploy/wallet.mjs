#!/usr/bin/env node
// Makes the account that deploys XFN on Algorand and administers it at first, and shows its address.
//
//   node deploy/wallet.mjs           makes the account
//   node deploy/wallet.mjs --show    shows the address of the account that is there
//
// The account is written to .env next to this script, readable by you alone: its 25 words, as XFN_DEPLOYER_MNEMONIC,
// and the private key they stand for, as XFN_DEPLOYER_KEY. The words are what a wallet such as Pera asks for to
// import the account. Neither the words nor the key are ever shown: open the file to read them. If there is a .env
// already, nothing is written and this stops with an error.
//
// deploy.mjs takes the account from .env when DEPLOYER_MNEMONIC is not set, and takes its address as the
// administrator when it is given no --admin.
//
// Send ALGO to the address before deploying: 3 for the token and 3 for the bridge. deploy.mjs refuses to start with
// less. The asset's reserve address needs no account of its own: it is the controller's, which has no key.
//
// .env is not part of the repository and must never be. Whoever has the words or the key has the account, and until
// the administration is handed over, the token. Keep a copy of the words somewhere safe: there is no other way back.
// A token on the main network should be handed to a multisig soon: see "Deploy" in ../README.md.
import fs from 'node:fs';
import path from 'node:path';
import algosdk from 'algosdk';

export const WORDS_NAME = 'XFN_DEPLOYER_MNEMONIC';
export const KEY_NAME = 'XFN_DEPLOYER_KEY';
export const ENV_FILE = path.resolve(import.meta.dirname, '.env');
const name = (file) => path.relative(process.cwd(), file);

/** The account that a .env file holds, or undefined if there is no such file. Fails if the file holds none. */
export function readWallet(file = ENV_FILE) {
  if (!fs.existsSync(file)) return undefined;
  const value = (key) => {
    const line = fs.readFileSync(file, 'utf8').split('\n').find((text) => text.trim().startsWith(`${key}=`));
    return line?.slice(line.indexOf('=') + 1).trim().replace(/^["']|["']$/g, '') || undefined;
  };
  const [words, key] = [value(WORDS_NAME), value(KEY_NAME)];
  if (!words && !key) throw new Error(`${name(file)} holds no account`);
  let account;
  try {
    account = words ? algosdk.mnemonicToSecretKey(words) : { sk: new Uint8Array(Buffer.from(key, 'base64')) };
    if (account.sk.length !== 64) throw new Error('wrong length');
  } catch {
    throw new Error(`${name(file)}: ${words ? `${WORDS_NAME} must be the 25 words of an account` : `${KEY_NAME} must be a private key in base64`}`);
  }
  if (words && key && Buffer.from(account.sk).toString('base64') !== key) throw new Error(`${KEY_NAME} is not the key of ${WORDS_NAME}. Take one of them out`);
  const words25 = words ?? algosdk.secretKeyToMnemonic(account.sk);
  return { words: words25, address: algosdk.mnemonicToSecretKey(words25).addr.toString() };
}

/** Writes a new account into a file that does not exist yet. Never touches one that does. */
export function makeWallet(file = ENV_FILE) {
  const account = algosdk.generateAccount();
  const text = `# Made by deploy/wallet.mjs: the account that deploys XFN on Algorand. Never commit or share this file.
# The 25 words import the account anywhere, for example in Pera. The key is the same account in base64.
${WORDS_NAME}="${algosdk.secretKeyToMnemonic(account.sk)}"
${KEY_NAME}=${Buffer.from(account.sk).toString('base64')}
`;
  try {
    // Fails if the file is there, and is its owner's alone from the first byte.
    fs.writeFileSync(file, text, { mode: 0o600, flag: 'wx' });
  } catch (error) {
    if (error.code !== 'EEXIST') throw error;
    throw new Error(`${name(file)} exists already. Nothing was changed. `
      + 'To see the address of its account: node deploy/wallet.mjs --show. To make another account, move that file away first');
  }
  return account.addr.toString();
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) {
  try {
    const args = process.argv.slice(2);
    if (args.some((arg) => arg !== '--show')) throw new Error('Usage: wallet.mjs [--show]');
    let address;
    if (args.includes('--show')) {
      address = readWallet()?.address;
      if (!address) throw new Error(`There is no ${name(ENV_FILE)}. Make the account first: node deploy/wallet.mjs`);
    } else {
      address = makeWallet();
      console.log(`Made a new account. Its words and key are in ${name(ENV_FILE)}, readable by you alone.\n`);
    }
    console.log(`Address  ${address}\n\nThe same address on the main and the test network. Send it 3 ALGO before deploying the token.`);
  } catch (error) {
    console.error(`Stopped: ${error.message}`);
    process.exitCode = 1;
  }
}
