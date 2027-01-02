// Tests of the lookup of a build's attestation on GitHub (SEP-55), against a stand-in for its API.
//   node --test deploy/*.test.mjs
import assert from 'node:assert/strict';
import http from 'node:http';
import test from 'node:test';
import { DeployError, attestation } from './deploy.mjs';

const HASH = 'ab'.repeat(32);
const COMMIT = 'c0ffee'.repeat(6) + 'c0ff';

/** An attestation as GitHub returns it: an in-toto statement, Base64 in a DSSE envelope. */
function bundle({ digest = HASH, uri = 'git+https://github.com/FortisNet/contracts@refs/tags/xfn-stellar-v1.0.0', commit = COMMIT } = {}) {
  const statement = {
    _type: 'https://in-toto.io/Statement/v1', subject: [{ name: 'xfn_controller.wasm', digest: { sha256: digest } }],
    predicate: { buildDefinition: { resolvedDependencies: [{ uri, digest: { gitCommit: commit } }] } },
  };
  return { bundle: { dsseEnvelope: { payload: Buffer.from(JSON.stringify(statement)).toString('base64') } } };
}

/** GitHub answering with `status` and `body` until the test ends. Returns the paths that were asked for. */
async function github(t, status, body) {
  const asked = [];
  const server = http.createServer((request, response) => {
    asked.push(request.url);
    response.writeHead(status, { 'content-type': 'application/json' });
    response.end(JSON.stringify(body));
  });
  await new Promise((resolve) => { server.listen(0, '127.0.0.1', resolve); });
  process.env.XFN_ATTESTATION_API = `http://127.0.0.1:${server.address().port}`;
  t.after(() => { delete process.env.XFN_ATTESTATION_API; server.close(); });
  return asked;
}

test('an attested build names the commit and the tag it was built from', async (t) => {
  const asked = await github(t, 200, { attestations: [bundle()] });
  assert.deepEqual(await attestation(HASH), { commit: COMMIT, ref: 'refs/tags/xfn-stellar-v1.0.0' });
  assert.deepEqual(asked, [`/repos/FortisNet/contracts/attestations/sha256:${HASH}`]);
});

test('a build that GitHub has not attested has none', async (t) => {
  await t.test('unknown hash', async (t2) => {
    await github(t2, 404, { message: 'Not Found' });
    assert.equal(await attestation(HASH), null);
  });
  const others = [
    ['an empty answer', {}],
    ['an attestation of another file', { attestations: [bundle({ digest: 'cd'.repeat(32) })] }],
    ['a build from another repository', { attestations: [bundle({ uri: 'git+https://github.com/someone/contracts@refs/heads/main' })] }],
    ['a repository whose name only begins alike', { attestations: [bundle({ uri: 'git+https://github.com/FortisNet/contracts-fork@refs/heads/main' })] }],
    ['no commit', { attestations: [bundle({ commit: null })] }],
    ['a payload that is not a statement', { attestations: [{ bundle: { dsseEnvelope: { payload: 'bm90IGpzb24=' } } }] }],
  ];
  for (const [name, body] of others) {
    await t.test(name, async (t2) => {
      await github(t2, 200, body);
      assert.equal(await attestation(HASH), null);
    });
  }
  await t.test('the right one among others is found', async (t2) => {
    await github(t2, 200, { attestations: [bundle({ digest: 'cd'.repeat(32) }), bundle()] });
    assert.equal((await attestation(HASH)).commit, COMMIT);
  });
});

test('when GitHub cannot be asked, that is an error and not a missing attestation', async (t) => {
  await t.test('an error answer', async (t2) => {
    await github(t2, 500, {});
    await assert.rejects(attestation(HASH), (error) => error instanceof DeployError && /HTTP 500/.test(error.message));
  });
  await t.test('nothing listening', async () => {
    process.env.XFN_ATTESTATION_API = 'http://127.0.0.1:1';
    await assert.rejects(attestation(HASH), /could not be asked/).finally(() => { delete process.env.XFN_ATTESTATION_API; });
  });
});
