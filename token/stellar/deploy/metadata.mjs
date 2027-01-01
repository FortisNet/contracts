#!/usr/bin/env node
// The Stellar info file of XFN: what wallets and explorers show for the asset. See "Metadata" in ../README.md.
//
//   node deploy/metadata.mjs --write G...   Write ../metadata/stellar.toml for this issuer
//   node deploy/metadata.mjs G...           The file here is the one this issuer needs
//   node deploy/metadata.mjs G... --live    And the website serves exactly it, to any other website
//
// Stellar keeps no description or logo of an asset. The issuer account names a home domain, and clients read
// https://<home domain>/.well-known/stellar.toml (SEP-1) for the asset's name, description and logo. The issuer is
// locked after deployment, so its home domain can never change: the file has to stay at that address for good.
// What the file says can still be corrected, because the ledger holds no hash of it.
//
// The file names the issuer, so it can only be written once the issuer account is chosen. It is the file for the
// public network. Needs Node.js 22+ and nothing else.
import fs from 'node:fs';
import path from 'node:path';

export const HOME_DOMAIN = 'token.fortisnet.io';
export const TOML_URL = `https://${HOME_DOMAIN}/.well-known/stellar.toml`;
const FILE = path.resolve(import.meta.dirname, '../metadata/stellar.toml');
// The logo is a PNG, as SEP-1 asks; it is the file the Algorand asset uses, which never changes.
const LOGO = `https://${HOME_DOMAIN}/assets/xfn-token.png`;
const DESCRIPTION = 'FortisNet Token (XFN) is a multichain digital token designed for the AI agent economy.';
const CONDITIONS = 'At most 2,000,000,000 XFN can exist on Stellar. The issuer account is locked: only the controller '
  + 'contract creates XFN, for the genesis supply and for XFN burned on another network. XFN cannot be frozen or taken back.';

export class MetadataError extends Error {}
const refuse = (message) => { throw new MetadataError(message); };

export const isAccount = (text) => /^G[A-Z2-7]{55}$/.test(text ?? '');

/** The info file for XFN issued by `issuer` on the public network. */
export function render(issuer) {
  if (!isAccount(issuer)) refuse('The issuer must be a Stellar account (G...)');
  return `# XFN on Stellar. Written by token/stellar/deploy/metadata.mjs in github.com/FortisNet/contracts; do not edit by hand.
VERSION = "2.7.0"
NETWORK_PASSPHRASE = "Public Global Stellar Network ; September 2015"
ACCOUNTS = ["${issuer}"]

[DOCUMENTATION]
ORG_NAME = "FortisNet"
ORG_URL = "https://${HOME_DOMAIN}"
ORG_LOGO = "${LOGO}"
ORG_TWITTER = "fortisnet"
ORG_GITHUB = "FortisNet"

[[CURRENCIES]]
code = "XFN"
issuer = "${issuer}"
status = "live"
display_decimals = 2
name = "FortisNet Token"
desc = "${DESCRIPTION}"
conditions = "${CONDITIONS}"
image = "${LOGO}"
max_number = 2000000000
is_asset_anchored = false
`;
}

/** The file here is the one `issuer` needs. Returns its bytes. */
export function checkLocal(issuer, file = FILE) {
  const wanted = render(issuer);
  if (!fs.existsSync(file)) refuse(`metadata/stellar.toml is missing. Write it: node deploy/metadata.mjs --write ${issuer}`);
  if (fs.readFileSync(file, 'utf8') !== wanted) {
    refuse(`metadata/stellar.toml is not the file for ${issuer}. Write it again: node deploy/metadata.mjs --write ${issuer}`);
  }
  return Buffer.from(wanted);
}

/**
 * The website serves exactly the file here, and lets any other website read it, which SEP-1 requires because
 * wallets fetch it from the browser. XFN_STELLAR_TOML_URL names another address, for the tests.
 */
export async function checkLive(issuer, file = FILE) {
  const wanted = checkLocal(issuer, file);
  const url = process.env.XFN_STELLAR_TOML_URL || TOML_URL;
  let response;
  try {
    response = await fetch(url, { headers: { Origin: 'https://example.org' }, redirect: 'error', signal: AbortSignal.timeout(20_000) });
  } catch (error) {
    return refuse(`${url} could not be read: ${error.cause?.code ?? error.message}`);
  }
  if (response.status !== 200) refuse(`${url} answered HTTP ${response.status}. Publish metadata/stellar.toml there first`);
  if (response.headers.get('access-control-allow-origin') !== '*') refuse(`${url} must be served with Access-Control-Allow-Origin: *`);
  if (!Buffer.from(await response.arrayBuffer()).equals(wanted)) refuse(`${url} is not metadata/stellar.toml of this repository`);
  return url;
}

async function main(argv) {
  const flags = argv.filter((a) => a.startsWith('--'));
  const [issuer, ...rest] = argv.filter((a) => !a.startsWith('--'));
  if (rest.length || flags.some((f) => !['--write', '--live'].includes(f)) || !isAccount(issuer)) {
    refuse('Usage: metadata.mjs <issuer G...> [--write | --live]');
  }
  if (flags.includes('--write')) {
    fs.mkdirSync(path.dirname(FILE), { recursive: true });
    fs.writeFileSync(FILE, render(issuer));
    return console.log(`Wrote ${path.relative(process.cwd(), FILE)} for ${issuer}.\nPublish it at ${TOML_URL}`);
  }
  checkLocal(issuer);
  console.log(`Issuer ${issuer}\nFile   ${TOML_URL}\nLogo   ${LOGO}\n\nmetadata/stellar.toml is the file for this issuer.`);
  if (flags.includes('--live')) console.log(`${await checkLive(issuer)} serves exactly it. The issuer can be locked.`);
  return undefined;
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) {
  main(process.argv.slice(2)).catch((error) => {
    console.error(error instanceof MetadataError ? error.message : error.stack);
    process.exitCode = 1;
  });
}
