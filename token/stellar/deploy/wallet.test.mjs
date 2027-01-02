// Tests of wallet.mjs, with the real Stellar CLI and a configuration folder of their own.
//   node --test deploy/*.test.mjs
import assert from 'node:assert/strict';
import child from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { isAccount } from './metadata.mjs';
import { describeAccount } from './wallet.mjs';

const SCRIPT = path.join(import.meta.dirname, 'wallet.mjs');

/** A folder for the CLI's identities and the .env, and a way to run the script with them. */
function sandbox(t) {
  const folder = fs.mkdtempSync(path.join(os.tmpdir(), 'xfn-wallet-'));
  t.after(() => fs.rmSync(folder, { recursive: true }));
  const env = { ...process.env, XDG_CONFIG_HOME: path.join(folder, 'config'), XFN_DEPLOY_ENV: path.join(folder, '.env'), STELLAR_NO_UPDATE_CHECK: '1' };
  const run = (command, ...args) => child.spawnSync(command, args, { env, encoding: 'utf8' });
  return { file: env.XFN_DEPLOY_ENV, script: (...args) => run(process.execPath, SCRIPT, ...args), stellar: (...args) => run('stellar', ...args) };
}

test('it makes two accounts, keeps their secrets in a file only the owner reads, and prints none', (t) => {
  const { file, script, stellar } = sandbox(t);
  const made = script();
  assert.equal(made.status, 0, made.stderr);
  const text = fs.readFileSync(file, 'utf8');
  assert.equal(fs.statSync(file).mode & 0o777, 0o600);
  const value = (name) => new RegExp(`^${name}="?([^"\\n]+)"?$`, 'm').exec(text)?.[1];
  const shown = [...made.stdout.matchAll(/G[A-Z2-7]{55}/g)].map((match) => match[0]);
  assert.equal(shown.length, 2);
  assert.ok(shown.every(isAccount) && shown[0] !== shown[1]);
  for (const [index, role] of ['DEPLOYER', 'ISSUER'].entries()) {
    const [key, words] = [value(`XFN_${role}_KEY`), value(`XFN_${role}_MNEMONIC`)];
    assert.match(key, /^S[A-Z2-7]{55}$/);
    assert.equal(words.split(' ').length, 24);
    assert.ok(text.includes(`# Address: ${shown[index]}`));
    // The file holds the keys of the identities the CLI signs with.
    const name = `xfn-${role.toLowerCase()}`;
    assert.equal(stellar('keys', 'public-key', name).stdout.trim(), shown[index]);
    assert.equal(stellar('keys', 'secret', name).stdout.trim(), key);
    for (const secret of [key, words, words.split(' ').slice(0, 4).join(' ')]) assert.ok(!`${made.stdout}${made.stderr}`.includes(secret), 'a secret was printed');
  }
});

test('it never overwrites a file or an identity that is there', (t) => {
  const { file, script, stellar } = sandbox(t);
  assert.equal(script().status, 0);
  const before = fs.readFileSync(file, 'utf8');
  const again = script();
  assert.equal(again.status, 1);
  assert.match(again.stderr, /exists already\. Nothing was changed/);
  assert.equal(fs.readFileSync(file, 'utf8'), before);
  // Without the file but with the identities, it still stops, and makes no file.
  fs.rmSync(file);
  const third = script();
  assert.equal(third.status, 1);
  assert.match(third.stderr, /already has the identities xfn-deployer and xfn-issuer/);
  assert.ok(!fs.existsSync(file));
  assert.equal(stellar('keys', 'ls').stdout.trim().split('\n').length, 2);
});

test('asking for the accounts before they are made, or with anything else, is refused', (t) => {
  const { script } = sandbox(t);
  assert.match(script('--account', 'mainnet').stderr, /not made yet/);
  assert.match(script('--account', 'devnet').stderr, /Usage/);
  assert.match(script('--help').stderr, /Usage/);
});

test('it takes an issuer that a search found, under a name of its own, and replaces nothing', (t) => {
  const { file, script, stellar } = sandbox(t);
  assert.equal(script().status, 0);
  const [env, issuer] = [fs.readFileSync(file, 'utf8'), stellar('keys', 'public-key', 'xfn-issuer').stdout.trim()];
  // A key as deploy/vanity.c writes it: here one the CLI makes, which is then forgotten again.
  stellar('keys', 'generate', 'found');
  const [key, address] = [stellar('keys', 'secret', 'found').stdout.trim(), stellar('keys', 'public-key', 'found').stdout.trim()];
  stellar('keys', 'rm', 'found', '--force');
  const found = path.join(path.dirname(file), '.env.issuer');
  const write = (text) => fs.writeFileSync(found, text, { mode: 0o600 });

  write('XFN_ISSUER_KEY=not a key\n');
  assert.match(script('--issuer-from', found).stderr, /not a file that deploy\/vanity\.c wrote/);
  write(`# Address: ${issuer}\nXFN_ISSUER_KEY=${key}\n`);
  assert.match(script('--issuer-from', found).stderr, /is not the key of/);
  assert.ok(!stellar('keys', 'ls').stdout.includes('xfn-issuer-vanity'), 'a refused key leaves no identity');
  assert.match(script('--issuer-from', path.join(path.dirname(file), 'missing')).stderr, /does not exist/);

  write(`# Address: ${address}\nXFN_ISSUER_KEY=${key}\n`);
  const taken = script('--issuer-from', found);
  assert.equal(taken.status, 0, taken.stderr);
  assert.equal(stellar('keys', 'public-key', 'xfn-issuer-vanity').stdout.trim(), address);
  assert.ok(taken.stdout.includes(address) && /Asset contract +C[A-Z2-7]{55}/.test(taken.stdout));
  assert.ok(!`${taken.stdout}${taken.stderr}`.includes(key), 'the secret key was printed');
  // The accounts made before are as they were, and a second issuer is not taken over the first.
  assert.equal(fs.readFileSync(file, 'utf8'), env);
  assert.equal(stellar('keys', 'public-key', 'xfn-issuer').stdout.trim(), issuer);
  assert.match(script('--issuer-from', found).stderr, /already has the identity xfn-issuer-vanity/);
});

test('it says what the network knows of an account', () => {
  assert.match(describeAccount('deployer', null)[0], /No account yet\. Send XLM/);
  assert.deepEqual(describeAccount('deployer', { xlm: '12.5000000', locked: false, homeDomain: null }), ['  Holds        12.5000000 XLM']);
  const issuer = describeAccount('issuer', { xlm: '2.0000000', locked: true, homeDomain: 'token.fortisnet.io' }).join('\n');
  assert.match(issuer, /Holds +2\.0000000 XLM/);
  assert.match(issuer, /Locked +yes/);
  assert.match(issuer, /Home domain +token\.fortisnet\.io/);
  assert.match(describeAccount('issuer', { xlm: '2', locked: false, homeDomain: null }).join('\n'), /Locked +no\n.*not set/);
});
