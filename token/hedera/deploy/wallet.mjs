#!/usr/bin/env node
// Makes the account that deploys XFN on Hedera and is its first administrator, and keeps it in deploy/.env.
//
//   node deploy/wallet.mjs          Make the account, write deploy/.env and show its address
//   node deploy/wallet.mjs --show   Show the address of the account that is there
//   node deploy/wallet.mjs --account [testnet|mainnet]
//                                   Ask the network whether the account exists yet, and show both of its names:
//                                   the 0x address and the Hedera account ID (0.0.…), with its HBAR. Reads only.
//                                   Without a network it asks both.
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
import { HDNodeWallet, Mnemonic, SigningKey, Wallet, randomBytes } from 'ethers';

export const WORDS_NAME = 'XFN_DEPLOYER_MNEMONIC';
export const KEY_NAME = 'XFN_DEPLOYER_KEY';
export const ENV_FILE = path.resolve(import.meta.dirname, '.env');

export class WalletError extends Error {}

// The public mirror nodes, as in deploy.mjs. Named here too because deploy.mjs imports this file.
const MIRRORS = { mainnet: 'https://mainnet.mirrornode.hedera.com', testnet: 'https://testnet.mirrornode.hedera.com' };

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

/**
 * What a network's mirror node knows of an address: the Hedera account ID, the EVM address, the HBAR it holds and
 * its key. Null if there is no account yet: on Hedera an account exists once HBAR has been sent to its address.
 */
export async function accountOn(networkName, address) {
  const url = `${process.env.HEDERA_MIRROR_URL || MIRRORS[networkName]}/api/v1/accounts/${address}`;
  const response = await fetch(url, { signal: AbortSignal.timeout(20_000) });
  if (!response.ok && response.status !== 404) throw new WalletError(`The mirror node answered HTTP ${response.status}`);
  const found = response.status === 404 ? null : await response.json();
  if (!found || found.deleted) return null;
  return {
    id: found.account, evmAddress: found.evm_address, tinybars: BigInt(found.balance?.balance ?? 0),
    keyType: found.key?._type ?? null, key: found.key?.key ?? null,
  };
}

/**
 * The lines to show for an account as `accountOn` found it, and whether it is the account of this key. An account
 * that HBAR has just created has no key on record until it sends its first transaction; that is in order.
 */
export function describeAccount(wallet, found) {
  if (!found) {
    return { ok: false, lines: ['No account yet. Send HBAR to the address above; the network then makes the account.'] };
  }
  const hbar = `${found.tinybars / 100_000_000n}.${String(found.tinybars % 100_000_000n).padStart(8, '0')}`;
  const lines = [`Account ID   ${found.id}`, `Holds        ${hbar} HBAR`];
  const problems = [];
  if (String(found.evmAddress).toLowerCase() !== wallet.address.toLowerCase()) {
    problems.push(`The account's own EVM address is ${found.evmAddress}, not this one. Do not deploy with it.`);
  }
  if (found.key === null) {
    lines.push('Key          none on record yet: the account takes this key with the first transaction it sends');
  } else if (found.keyType !== 'ECDSA_SECP256K1'
    || found.key.toLowerCase() !== SigningKey.computePublicKey(wallet.key, true).slice(2)) {
    problems.push(`The account's key (${found.keyType}) is not the key of the file. Do not deploy with it.`);
  } else lines.push('Key          the key of the file');
  return { ok: problems.length === 0, lines: [...lines, ...problems.map((problem) => `FAIL ${problem}`)] };
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) {
  try {
    if (process.argv.includes('--account')) {
      const wallet = readWallet();
      if (!wallet) throw new WalletError(`There is no ${ENV_FILE}. Make it with: node deploy/wallet.mjs`);
      const named = process.argv[process.argv.indexOf('--account') + 1];
      if (named !== undefined && !['testnet', 'mainnet'].includes(named)) throw new WalletError('Usage: wallet.mjs --account [testnet|mainnet]');
      console.log(`Address      ${wallet.address}`);
      let wrong = false;
      for (const networkName of named ? [named] : ['mainnet', 'testnet']) {
        const { ok, lines } = describeAccount(wallet, await accountOn(networkName, wallet.address));
        console.log(`\n${networkName}\n  ${lines.join('\n  ')}`);
        wrong ||= lines.some((line) => line.startsWith('FAIL'));
        if (named && !ok) process.exitCode = 1;
      }
      if (wrong) process.exitCode = 1;
    } else if (process.argv.includes('--show')) {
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
