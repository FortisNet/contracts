#!/usr/bin/env node
// Checks the metadata of XFN on Hedera: its description and logos, as HIP-405 asks.
//
//   node deploy/metadata.mjs          The files in ../metadata are in order and the controller links to them
//   node deploy/metadata.mjs --live   And the website serves exactly these files, to any other website
//
// The token's memo and its metadata field hold the link to ../metadata/hedera.json. The link can change only while
// the token has an admin key, and never once that key is removed. Hedera keeps no hash of the file. What it says
// stays true only as long as the website serves this file.
import fs from 'node:fs';

const here = (name) => new URL(name, import.meta.url);
const controller = fs.readFileSync(here('../src/FortisNetTokenController.sol'), 'utf8');
/** The link in the token's memo. */
export const METADATA_URL = controller.match(/string private constant METADATA_URL = "([^"]+)";/)?.[1];
const DESCRIPTION = 'FortisNet Token (XFN) is a multichain digital token designed for the AI agent economy.';

export class MetadataError extends Error {}

/** The files here are in order. Returns what should be published. */
export function checkLocal() {
  const [file, logo] = [fs.readFileSync(here('../metadata/hedera.json')), fs.readFileSync(here('../metadata/xfn-token.svg'))];
  const metadata = JSON.parse(file);
  const problems = [];
  // A memo holds at most 100 bytes.
  if (!METADATA_URL?.startsWith('https://') || Buffer.byteLength(METADATA_URL) > 100) problems.push('METADATA_URL must be an https link of at most 100 bytes');
  if (metadata.description !== DESCRIPTION) problems.push('description must be the one every chain uses');
  if (metadata.website !== 'https://token.fortisnet.io') problems.push('website must be https://token.fortisnet.io');
  for (const kind of ['light', 'dark']) {
    if (!/^https:\/\/token\.fortisnet\.io\/.+\.svg$/.test(metadata[`${kind}Logo`] ?? '') || metadata[`${kind}LogoType`] !== 'image/svg+xml') {
      problems.push(`${kind}Logo must be an SVG on token.fortisnet.io, with its type`);
    }
  }
  if (!logo.toString().includes('<svg')) problems.push('metadata/xfn-token.svg is not an SVG');
  if (problems.length) throw new MetadataError(problems.join('\n'));
  return { file, logo, metadata };
}

/** What the website serves is what is here. Returns the problems found; none means it is ready. */
export async function checkLive() {
  const { file, logo, metadata } = checkLocal();
  const problems = [];
  const wanted = new Map([[METADATA_URL, ['The metadata', file]], [metadata.lightLogo, ['The logo', logo]], [metadata.darkLogo, ['The logo', logo]]]);
  for (const [url, [name, bytes]] of wanted) {
    try {
      const response = await fetch(url, { headers: { Origin: 'https://example.org' }, redirect: 'error', signal: AbortSignal.timeout(20_000) });
      if (!response.ok) { problems.push(`${name} is not at ${url}: status ${response.status}`); continue; }
      if (!bytes.equals(Buffer.from(await response.arrayBuffer()))) problems.push(`${name} at ${url} is not the file in metadata/`);
      // Without this header a wallet or explorer that runs in a browser cannot read it.
      if (response.headers.get('access-control-allow-origin') !== '*') problems.push(`${url} is served without "Access-Control-Allow-Origin: *"`);
    } catch (error) {
      problems.push(`${name} could not be fetched from ${url}: ${error.cause?.message ?? error.message}`);
    }
  }
  return problems;
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) {
  try {
    const { metadata } = checkLocal();
    console.log(`Link   ${METADATA_URL}\nLogo   ${metadata.lightLogo}\n\nThe files in metadata/ are in order and the controller links to them.`);
    if (process.argv.includes('--live')) {
      const problems = await checkLive();
      for (const problem of problems) console.log(`FAIL ${problem}`);
      if (problems.length) process.exitCode = 1;
      else console.log('The website serves exactly these files. The token can be created.');
    }
  } catch (error) {
    console.error(error instanceof MetadataError ? `Stopped:\n${error.message}` : error);
    process.exitCode = 1;
  }
}
