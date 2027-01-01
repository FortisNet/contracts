// Tests of metadata.mjs: what the info file says, and that it is only accepted when the website serves exactly it.
//   node --test deploy/
import assert from 'node:assert/strict';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { HOME_DOMAIN, MetadataError, checkLive, checkLocal, isAccount, render } from './metadata.mjs';

const ISSUER = `G${'A'.repeat(55)}`;
const OTHER = `G${'B'.repeat(55)}`;

/** Serves `body` with `headers` until the test ends, and points checkLive at it. */
async function serve(t, status, body, headers = {}) {
  const server = http.createServer((request, response) => { response.writeHead(status, headers); response.end(body); });
  await new Promise((resolve) => { server.listen(0, '127.0.0.1', resolve); });
  process.env.XFN_STELLAR_TOML_URL = `http://127.0.0.1:${server.address().port}/.well-known/stellar.toml`;
  t.after(() => { delete process.env.XFN_STELLAR_TOML_URL; server.close(); });
}

function written(t, text) {
  const folder = fs.mkdtempSync(path.join(os.tmpdir(), 'xfn-stellar-'));
  t.after(() => fs.rmSync(folder, { recursive: true }));
  const file = path.join(folder, 'stellar.toml');
  if (text !== null) fs.writeFileSync(file, text);
  return file;
}

test('the info file names the issuer, the asset and a PNG logo on the home domain', () => {
  const toml = render(ISSUER);
  assert.equal(HOME_DOMAIN, 'token.fortisnet.io');
  for (const line of [
    `ACCOUNTS = ["${ISSUER}"]`, 'NETWORK_PASSPHRASE = "Public Global Stellar Network ; September 2015"',
    'ORG_URL = "https://token.fortisnet.io"', 'code = "XFN"', `issuer = "${ISSUER}"`, 'name = "FortisNet Token"',
    'image = "https://token.fortisnet.io/assets/xfn-token.png"', 'max_number = 2000000000', 'is_asset_anchored = false',
    'desc = "FortisNet Token (XFN) is a multichain digital token designed for the AI agent economy."',
  ]) assert.ok(toml.split('\n').includes(line), line);
  // SEP-1: a name of at most 20 characters, one issuance policy, and a file under 100 KB.
  assert.ok('FortisNet Token'.length <= 20 && Buffer.byteLength(toml) < 100_000);
  assert.ok(!/fixed_number|is_unlimited/.test(toml));
  assert.ok(isAccount(ISSUER) && !isAccount(`C${'A'.repeat(55)}`) && !isAccount('G123'));
  assert.throws(() => render('xfn-issuer'), MetadataError);
});

test('the file here has to be the one for the issuer', (t) => {
  assert.throws(() => checkLocal(ISSUER, written(t, null)), /is missing/);
  assert.throws(() => checkLocal(ISSUER, written(t, render(OTHER))), /not the file for/);
  assert.throws(() => checkLocal(ISSUER, written(t, `${render(ISSUER)}\n`)), /not the file for/);
  assert.ok(checkLocal(ISSUER, written(t, render(ISSUER))).equals(Buffer.from(render(ISSUER))));
});

test('the website has to serve exactly that file, to any other website', async (t) => {
  const file = written(t, render(ISSUER));
  const open = { 'access-control-allow-origin': '*' };
  await t.test('accepted', async (t2) => {
    await serve(t2, 200, render(ISSUER), open);
    assert.match(await checkLive(ISSUER, file), /stellar\.toml$/);
  });
  await t.test('not published', async (t2) => {
    await serve(t2, 404, 'Not found', open);
    await assert.rejects(checkLive(ISSUER, file), /HTTP 404/);
  });
  await t.test('closed to other websites', async (t2) => {
    await serve(t2, 200, render(ISSUER), { 'access-control-allow-origin': 'https://token.fortisnet.io' });
    await assert.rejects(checkLive(ISSUER, file), /Access-Control-Allow-Origin/);
  });
  await t.test('another issuer\'s file', async (t2) => {
    await serve(t2, 200, render(OTHER), open);
    await assert.rejects(checkLive(ISSUER, file), /is not metadata\/stellar\.toml/);
  });
  await t.test('a redirect', async (t2) => {
    await serve(t2, 302, '', { ...open, location: 'https://example.org/' });
    await assert.rejects(checkLive(ISSUER, file), /could not be read/);
  });
  await t.test('nothing listening', async () => {
    process.env.XFN_STELLAR_TOML_URL = 'http://127.0.0.1:1/.well-known/stellar.toml';
    await assert.rejects(checkLive(ISSUER, file), /could not be read/).finally(() => { delete process.env.XFN_STELLAR_TOML_URL; });
  });
});
