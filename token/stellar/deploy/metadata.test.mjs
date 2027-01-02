// Tests of metadata.mjs: what the info file says, and that it is only accepted when the website serves exactly it.
//   node --test deploy/*.test.mjs
import assert from 'node:assert/strict';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import {
  HOME_DOMAIN, LOGO_SHA256, MetadataError, checkLive, checkLocal, isAccount, isContract, render,
} from './metadata.mjs';

/** A Stellar address of the kind `version` names for 32 bytes of `fill`, with its checksum. */
function address(version, fill) {
  const bytes = [version, ...Array(32).fill(fill)];
  let crc = 0;
  for (const byte of bytes) {
    crc ^= byte << 8;
    for (let i = 0; i < 8; i++) crc = crc & 0x8000 ? ((crc << 1) ^ 0x1021) & 0xffff : (crc << 1) & 0xffff;
  }
  const bits = [...bytes, crc & 0xff, crc >> 8].map((b) => b.toString(2).padStart(8, '0')).join('');
  return bits.match(/.{5}/g).map((b) => 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567'[parseInt(b, 2)]).join('');
}
const [ISSUER, OTHER, CONTRACT] = [address(6 << 3, 1), address(6 << 3, 2), address(2 << 3, 1)];
// The same file as token.fortisnet.io/assets/xfn-token.png, kept with the Algorand token.
const LOGO = fs.readFileSync(path.resolve(import.meta.dirname, '../../algorand/metadata/xfn.png'));
const OPEN = { 'access-control-allow-origin': '*' };

/** A website with the info file and the logo as given, until the test ends; checkLive is pointed at it. */
async function serve(t, file, logo = { status: 200, body: LOGO, headers: { ...OPEN, 'content-type': 'image/png' } }) {
  const server = http.createServer((request, response) => {
    const answer = request.url === '/.well-known/stellar.toml' ? file : request.url === '/assets/xfn-token.png' ? logo : { status: 404 };
    response.writeHead(answer.status, answer.headers ?? {});
    response.end(answer.body ?? '');
  });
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
});

test('an address is accepted only with its kind and its checksum', () => {
  assert.ok(isAccount(ISSUER) && isContract(CONTRACT));
  assert.ok(!isAccount(CONTRACT) && !isContract(ISSUER), 'the other kind');
  // One character changed, as a typing mistake would.
  const mistyped = `${ISSUER.slice(0, 20)}${ISSUER[20] === 'A' ? 'B' : 'A'}${ISSUER.slice(21)}`;
  assert.ok(!isAccount(mistyped) && !isAccount(`G${'A'.repeat(55)}`), 'a wrong checksum');
  for (const bad of [undefined, '', 'G123', ISSUER.toLowerCase(), `${ISSUER}A`, 'xfn-issuer']) assert.ok(!isAccount(bad) && !isContract(bad));
  assert.throws(() => render(mistyped), MetadataError);
  assert.throws(() => render(CONTRACT), MetadataError);
});

test('the file here has to be the one for the issuer', (t) => {
  assert.throws(() => checkLocal(ISSUER, written(t, null)), /is missing/);
  assert.throws(() => checkLocal(ISSUER, written(t, render(OTHER))), /not the file for/);
  assert.throws(() => checkLocal(ISSUER, written(t, `${render(ISSUER)}\n`)), /not the file for/);
  assert.ok(checkLocal(ISSUER, written(t, render(ISSUER))).equals(Buffer.from(render(ISSUER))));
});

test('the website has to serve exactly that file and the logo, to any other website', async (t) => {
  const file = written(t, render(ISSUER));
  const good = { status: 200, body: render(ISSUER), headers: OPEN };
  const png = { ...OPEN, 'content-type': 'image/png' };
  assert.equal(LOGO_SHA256.length, 64);
  await t.test('accepted', async (t2) => {
    await serve(t2, good);
    assert.match(await checkLive(ISSUER, file), /stellar\.toml$/);
  });
  const refusals = [
    ['the file is not published', { status: 404, body: 'Not found', headers: OPEN }, undefined, /HTTP 404.*Publish/],
    ['the file is closed to other websites', { ...good, headers: { 'access-control-allow-origin': 'https://token.fortisnet.io' } }, undefined, /Access-Control-Allow-Origin/],
    ['another issuer\'s file', { ...good, body: render(OTHER) }, undefined, /is not metadata\/stellar\.toml/],
    ['a redirect', { status: 302, headers: { ...OPEN, location: 'https://example.org/' } }, undefined, /could not be read/],
    ['the logo is missing', good, { status: 404, headers: OPEN }, /xfn-token\.png answered HTTP 404/],
    ['the logo is closed to other websites', good, { status: 200, body: LOGO, headers: { 'content-type': 'image/png' } }, /xfn-token\.png must be served with Access/],
    ['the logo is not served as a PNG', good, { status: 200, body: LOGO, headers: { ...OPEN, 'content-type': 'application/octet-stream' } }, /image\/png/],
    ['another picture', good, { status: 200, body: Buffer.concat([LOGO, Buffer.from([0])]), headers: png }, /is not the XFN logo/],
  ];
  for (const [name, fileAnswer, logoAnswer, message] of refusals) {
    await t.test(name, async (t2) => {
      await serve(t2, fileAnswer, logoAnswer);
      await assert.rejects(checkLive(ISSUER, file), message);
    });
  }
  await t.test('nothing listening', async () => {
    process.env.XFN_STELLAR_TOML_URL = 'http://127.0.0.1:1/.well-known/stellar.toml';
    await assert.rejects(checkLive(ISSUER, file), /could not be read/).finally(() => { delete process.env.XFN_STELLAR_TOML_URL; });
  });
});
