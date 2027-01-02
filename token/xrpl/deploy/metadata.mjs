#!/usr/bin/env node
// The domain file of XFN: what wallets and explorers show for the token. See "Metadata" in ../README.md.
//
//   node deploy/metadata.mjs mainnet --write   Write ../metadata/xrp-ledger.toml for the recorded issuer
//   node deploy/metadata.mjs mainnet           The file here is the one the recorded issuer needs
//   node deploy/metadata.mjs mainnet --live    And the website serves exactly it, to any other website
//
// The ledger keeps no name, description or logo of an issued token. The issuing account names a domain, and clients
// read https://<domain>/.well-known/xrp-ledger.toml for them. The file names the issuer back, which is what shows
// that the account and the website belong together. What the file says can be corrected at any time, because the
// ledger holds no hash of it.
//
// The file names the issuer, so it can only be written once XFN is deployed. It is the file for the main network.
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { isValidClassicAddress } from 'xrpl';
import { CURRENCY, DOMAIN } from '../src/xfn.mjs';
import { RECORDS, readRecords, refuse, run } from './ledger.mjs';

export const TOML_URL = `https://${DOMAIN}/.well-known/xrp-ledger.toml`;
const FILE = path.resolve(import.meta.dirname, '../metadata/xrp-ledger.toml');
// The logo is the PNG the Algorand asset uses, which never changes.
const LOGO = `https://${DOMAIN}/assets/xfn-token.png`;
export const LOGO_SHA256 = '7cb9c0c72353d04f23801cd2688074dd233732a9329dc4ba6382e41ae0a14138';
const DESCRIPTION = 'FortisNet Token (XFN) is a multichain digital token designed for the AI agent economy.';

/** The domain file for XFN issued by `issuer` on the main network: the ledger's own format and XLS-26. */
export function render(issuer) {
  if (!isValidClassicAddress(issuer ?? '')) refuse('The issuer must be an XRP Ledger address (r...), typed exactly');
  return `# XFN on the XRP Ledger. Written by token/xrpl/deploy/metadata.mjs in github.com/FortisNet/contracts; do not edit by hand.

[[ACCOUNTS]]
address = "${issuer}"
network = "main"
desc = "Issuer of FortisNet Token (XFN)"

[[CURRENCIES]]
code = "${CURRENCY}"
issuer = "${issuer}"
network = "main"
display_decimals = 2

[[ISSUERS]]
address = "${issuer}"
name = "FortisNet"
desc = "FortisNet issues XFN from this account. It issues nothing else."
icon = "${LOGO}"

[[TOKENS]]
issuer = "${issuer}"
currency = "${CURRENCY}"
name = "FortisNet Token"
desc = "${DESCRIPTION}"
icon = "${LOGO}"
asset_class = "other"

[[TOKENS.URLS]]
url = "https://${DOMAIN}"
type = "website"
title = "FortisNet Token"

[[TOKENS.URLS]]
url = "https://x.com/fortisnet"
type = "social"
title = "X"

[[TOKENS.URLS]]
url = "https://t.me/FortisNet"
type = "social"
title = "Telegram"
`;
}

/** The file here is the one `issuer` needs. Returns its bytes. */
export function checkLocal(issuer, file = FILE) {
  const wanted = render(issuer);
  if (!fs.existsSync(file)) refuse('metadata/xrp-ledger.toml is missing. Write it: node deploy/metadata.mjs mainnet --write');
  if (fs.readFileSync(file, 'utf8') !== wanted) refuse(`metadata/xrp-ledger.toml is not the file for ${issuer}. Write it again with --write`);
  return Buffer.from(wanted);
}

/** Reads `url` as another website would. Returns the answer's bytes and content type. */
async function open(url, missing) {
  let response;
  try {
    response = await fetch(url, { headers: { Origin: 'https://example.org' }, redirect: 'error', signal: AbortSignal.timeout(20_000) });
  } catch (error) {
    return refuse(`${url} could not be read: ${error.cause?.code ?? error.message}`);
  }
  if (response.status !== 200) refuse(`${url} answered HTTP ${response.status}. ${missing}`);
  if (response.headers.get('access-control-allow-origin') !== '*') refuse(`${url} must be served with Access-Control-Allow-Origin: *`);
  return { body: Buffer.from(await response.arrayBuffer()), type: response.headers.get('content-type') ?? '' };
}

/**
 * The website serves exactly the file here and the logo it names, and lets any other website read both, which the
 * ledger's rules for this file require. XFN_XRPL_TOML_URL names another address for the file, and then the logo is
 * looked for on that website too; this is for the tests.
 */
export async function checkLive(issuer, file = FILE) {
  const wanted = checkLocal(issuer, file);
  const url = process.env.XFN_XRPL_TOML_URL || TOML_URL;
  const logoUrl = process.env.XFN_XRPL_TOML_URL ? new URL(new URL(LOGO).pathname, url).href : LOGO;
  const served = await open(url, 'Publish metadata/xrp-ledger.toml there first');
  if (!served.body.equals(wanted)) refuse(`${url} is not metadata/xrp-ledger.toml of this repository`);
  if (!/^(application\/toml|text\/plain)/.test(served.type)) refuse(`${url} must be served as application/toml or text/plain`);
  const logo = await open(logoUrl, 'The domain file names it as the logo');
  if (!logo.type.startsWith('image/png')) refuse(`${logoUrl} must be served as image/png`);
  if (crypto.createHash('sha256').update(logo.body).digest('hex') !== LOGO_SHA256) refuse(`${logoUrl} is not the XFN logo`);
  return url;
}

export async function main(argv) {
  const flags = argv.filter((a) => a.startsWith('--'));
  const [networkName, ...rest] = argv.filter((a) => !a.startsWith('--'));
  if (rest.length || networkName !== 'mainnet' || flags.some((f) => !['--write', '--live'].includes(f))) refuse('Usage: metadata.mjs mainnet [--write | --live]');
  const issuer = readRecords(process.env.XFN_XRPL_RECORDS || RECORDS).mainnet?.issuer ?? refuse('XFN is not recorded on mainnet. Deploy it first');
  if (flags.includes('--write')) {
    fs.mkdirSync(path.dirname(FILE), { recursive: true });
    fs.writeFileSync(FILE, render(issuer));
    return console.log(`Wrote ${path.relative(process.cwd(), FILE)} for ${issuer}.\nPublish it at ${TOML_URL}`);
  }
  checkLocal(issuer);
  console.log(`Issuer ${issuer}\nFile   ${TOML_URL}\nLogo   ${LOGO}\n\nmetadata/xrp-ledger.toml is the file for this issuer.`);
  if (flags.includes('--live')) console.log(`${await checkLive(issuer)} serves exactly it, and the logo is online.`);
  return undefined;
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) run(main);
