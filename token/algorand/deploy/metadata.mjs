#!/usr/bin/env node
// Checks the metadata of XFN on Algorand: its name, description and logo, as ARC-3 asks.
//
//   node deploy/metadata.mjs                   The files in ../metadata match each other and the controller
//   node deploy/metadata.mjs --live            And the website serves the logo and a file, to any other website
//   node deploy/metadata.mjs --app ID --live   And that file is exactly the one for the controller with this ID
//
// The file names the controller's application ID, as ARC-62 asks, so that a wallet or explorer finds the application
// that knows the circulating supply. The ID exists only once the controller does. So ../metadata/algorand.json has 0
// in its place, the controller works out the hash of the file with its own ID, and the deployment writes that file,
// to be published before the asset is created. Nobody can change the link or the hash once the asset exists.
import crypto from 'node:crypto';
import fs from 'node:fs';

const here = (name) => new URL(name, import.meta.url);
const controller = fs.readFileSync(here('../xfn/controller.py'), 'utf8');
const text = (literal) => literal.replaceAll('\\n', '\n');
/** As in the asset: the link ends in #arc3, which is not part of what is fetched. */
export const ASSET_URL = controller.match(/^ASSET_URL = "([^"]+)"$/m)?.[1];
// The two parts of the file as the controller has them, around its ID.
const HEAD = text([...(controller.match(/^METADATA_HEAD = \(\n(.*?)^\)$/ms)?.[1] ?? '').matchAll(/^ {4}b'(.*)'$/gm)].map((m) => m[1]).join(''));
const TAIL = text(controller.match(/^METADATA_TAIL = b"(.*)"$/m)?.[1] ?? '');
const sha256 = (bytes) => crypto.createHash('sha256').update(bytes).digest();

export class MetadataError extends Error {}

/** The file for the controller with this application ID: what is published, and what the asset holds the hash of. */
export function render(application) {
  if (!/^[1-9]\d*$/.test(String(application))) throw new MetadataError('The application ID must be a number above zero');
  const file = Buffer.from(`${HEAD}${application}${TAIL}`);
  return { file, hash: sha256(file).toString('hex') };
}

/** The files here agree with each other and with the controller. */
export function checkLocal() {
  const [file, image] = [fs.readFileSync(here('../metadata/algorand.json')), fs.readFileSync(here('../metadata/xfn.png'))];
  const metadata = JSON.parse(file);
  const problems = [];
  if (!ASSET_URL?.endsWith('#arc3') || Buffer.byteLength(ASSET_URL) > 96) problems.push('ASSET_URL must end in #arc3 and fit in 96 bytes');
  if (!file.equals(Buffer.from(`${HEAD}0${TAIL}`))) problems.push('METADATA_HEAD and METADATA_TAIL in xfn/controller.py must be metadata/algorand.json around its application ID; then compile again');
  if (metadata.image_integrity !== `sha256-${sha256(image).toString('base64')}`) problems.push(`image_integrity must be sha256-${sha256(image).toString('base64')}`);
  if (metadata.name !== 'FortisNet Token' || metadata.unitName !== 'XFN' || metadata.decimals !== 6) problems.push('name, unitName and decimals must be those of the asset');
  if (metadata.properties?.['arc-62']?.['application-id'] !== 0) problems.push('properties.arc-62.application-id must be there, with 0 for the ID');
  if (problems.length) throw new MetadataError(problems.join('\n'));
  return { image, metadata };
}

/**
 * What the website serves is what will be in the asset. Returns the problems found; none means it is ready.
 * Without an application ID the metadata only has to be there, since its content waits for the controller.
 */
export async function checkLive(application) {
  const { image, metadata } = checkLocal();
  const problems = [];
  for (const [name, url, wanted] of [['The metadata', ASSET_URL.replace(/#arc3$/, ''), application && render(application).file], ['The logo', metadata.image, image]]) {
    try {
      const response = await fetch(url, { headers: { Origin: 'https://example.org' }, redirect: 'error', signal: AbortSignal.timeout(20_000) });
      if (!response.ok) { problems.push(`${name} is not at ${url}: status ${response.status}`); continue; }
      if (wanted && !wanted.equals(Buffer.from(await response.arrayBuffer()))) problems.push(`${name} at ${url} is not the file ${application ? `for application ${application}` : 'in metadata/'}`);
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
    const { metadata } = checkLocal();
    const at = process.argv.indexOf('--app');
    const application = at < 0 ? undefined : process.argv[at + 1] ?? '';
    console.log(`Link   ${ASSET_URL}\nLogo   ${metadata.image}`);
    if (at >= 0) console.log(`Hash   ${render(application).hash} for application ${application}`);
    console.log('\nThe files in metadata/ match each other and the controller.');
    if (process.argv.includes('--live')) {
      const problems = await checkLive(application);
      for (const problem of problems) console.log(`FAIL ${problem}`);
      if (problems.length) process.exitCode = 1;
      else console.log(at >= 0 ? 'The website serves exactly these files. The asset can be created.' : 'The website serves the logo and a metadata file, to any website.');
    }
  } catch (error) {
    console.error(error instanceof MetadataError ? `Stopped:\n${error.message}` : error);
    process.exitCode = 1;
  }
}
