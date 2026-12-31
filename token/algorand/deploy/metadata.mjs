#!/usr/bin/env node
// Checks the metadata of XFN on Algorand: its name, description and logo, as ARC-3 asks.
//
//   node deploy/metadata.mjs          The files in ../metadata match each other and the hash in the controller
//   node deploy/metadata.mjs --live   And the website serves exactly these files, to any other website
//
// The asset holds the link and the hash of ../metadata/algorand.json, and nobody can change either once it exists.
// So run this with --live before the asset is created. After a change to the file or the logo, it shows the new hash
// to put into ../xfn/controller.py; an asset that exists keeps the old one for good.
import crypto from 'node:crypto';
import fs from 'node:fs';

const here = (name) => new URL(name, import.meta.url);
const controller = fs.readFileSync(here('../xfn/controller.py'), 'utf8');
const constant = (name) => controller.match(new RegExp(`^${name} = "([^"]+)"$`, 'm'))?.[1];
/** As in the asset: the link ends in #arc3, which is not part of what is fetched. */
export const ASSET_URL = constant('ASSET_URL');
const sha256 = (bytes) => crypto.createHash('sha256').update(bytes).digest();

export class MetadataError extends Error {}

/** The files here agree with each other and with the controller. Returns what should be published. */
export function checkLocal() {
  const [file, image] = [fs.readFileSync(here('../metadata/algorand.json')), fs.readFileSync(here('../metadata/xfn.png'))];
  const metadata = JSON.parse(file);
  const hash = sha256(file).toString('hex');
  const problems = [];
  if (!ASSET_URL?.endsWith('#arc3') || Buffer.byteLength(ASSET_URL) > 96) problems.push('ASSET_URL must end in #arc3 and fit in 96 bytes');
  if (constant('METADATA_HASH') !== hash) problems.push(`METADATA_HASH in xfn/controller.py must be ${hash}; then compile again`);
  if (metadata.image_integrity !== `sha256-${sha256(image).toString('base64')}`) problems.push(`image_integrity must be sha256-${sha256(image).toString('base64')}`);
  if (metadata.name !== 'FortisNet Token' || metadata.unitName !== 'XFN' || metadata.decimals !== 6) problems.push('name, unitName and decimals must be those of the asset');
  if (problems.length) throw new MetadataError(problems.join('\n'));
  return { file, image, metadata, hash };
}

/** What the website serves is what is here. Returns the problems found; none means it is ready. */
export async function checkLive() {
  const { file, image, metadata } = checkLocal();
  const problems = [];
  for (const [name, url, wanted] of [['The metadata', ASSET_URL.replace(/#arc3$/, ''), file], ['The logo', metadata.image, image]]) {
    try {
      const response = await fetch(url, { headers: { Origin: 'https://example.org' }, redirect: 'error', signal: AbortSignal.timeout(20_000) });
      if (!response.ok) { problems.push(`${name} is not at ${url}: status ${response.status}`); continue; }
      if (!wanted.equals(Buffer.from(await response.arrayBuffer()))) problems.push(`${name} at ${url} is not the file in metadata/`);
      // Without this header a wallet or explorer that runs in a browser cannot read it. ARC-3 requires it.
      if (response.headers.get('access-control-allow-origin') !== '*') problems.push(`${url} is served without "Access-Control-Allow-Origin: *"`);
    } catch (error) {
      problems.push(`${name} could not be fetched from ${url}: ${error.cause?.message ?? error.message}`);
    }
  }
  return problems;
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) {
  try {
    const { hash, metadata } = checkLocal();
    console.log(`Link   ${ASSET_URL}\nHash   ${hash}\nLogo   ${metadata.image}\n\nThe files in metadata/ match each other and the controller.`);
    if (process.argv.includes('--live')) {
      const problems = await checkLive();
      for (const problem of problems) console.log(`FAIL ${problem}`);
      if (problems.length) process.exitCode = 1;
      else console.log('The website serves exactly these files. The asset can be created.');
    }
  } catch (error) {
    console.error(error instanceof MetadataError ? `Stopped:\n${error.message}` : error);
    process.exitCode = 1;
  }
}
