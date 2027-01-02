// Tests of the lookup of a build's attestation on GitHub (SEP-55), against a stand-in for its API.
//   node --test deploy/*.test.mjs
import assert from 'node:assert/strict';
import http from 'node:http';
import test from 'node:test';
import { DeployError, attestations } from './deploy.mjs';

const HASH = 'ab'.repeat(32);
const COMMIT = 'c0ffee'.repeat(6) + 'c0ff';

const TAG = 'refs/tags/xfn-stellar-v1.0.0';
const REPOSITORY = 'https://github.com/FortisNet/contracts';

/** An attestation as GitHub returns it: an in-toto statement, Base64 in a DSSE envelope. */
function bundle({
  digest = HASH, ref = TAG, repository = REPOSITORY, workflow = '.github/workflows/stellar-release.yml',
  uri = `git+${repository}@${ref}`, commit = COMMIT,
} = {}) {
  const statement = {
    _type: 'https://in-toto.io/Statement/v1',
    subject: [{ name: 'xfn_bridge.wasm', digest: { sha256: 'ee'.repeat(32) } }, { name: 'xfn_controller.wasm', digest: { sha256: digest } }],
    predicate: {
      buildDefinition: {
        externalParameters: { workflow: { ref, repository, path: workflow } },
        resolvedDependencies: [{ uri, digest: { gitCommit: commit } }],
      },
    },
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
  assert.deepEqual(await attestations(HASH), [{ commit: COMMIT, ref: TAG }]);
  assert.deepEqual(asked, [`/repos/FortisNet/contracts/attestations/sha256:${HASH}?per_page=100`]);
});

test('every release build of the same file is returned, whatever the order', async (t) => {
  // A commit that changes no contract builds the same file again, and each tagged build is attested.
  const [older, newer] = [{ commit: COMMIT, ref: TAG }, { commit: 'ab'.repeat(20), ref: 'refs/tags/xfn-stellar-v1.0.1' }];
  for (const order of [[older, newer], [newer, older]]) {
    await t.test(order.map((build) => build.ref.slice(-6)).join(' then '), async (t2) => {
      await github(t2, 200, { attestations: order.map((build) => bundle(build)) });
      const found = await attestations(HASH);
      assert.deepEqual(found, order);
      // The deployment takes the one for the commit it has checked out, so the order cannot matter.
      assert.deepEqual(found.find((build) => build.commit === newer.commit), newer);
    });
  }
});

test('a second page of attestations is read too', async (t) => {
  let port;
  const server = http.createServer((request, response) => {
    const second = request.url.includes('after=2');
    response.writeHead(200, second ? {} : { link: `<http://127.0.0.1:${port}/repos/FortisNet/contracts/attestations/sha256:${HASH}?per_page=100&after=2>; rel="next"` });
    response.end(JSON.stringify({ attestations: [bundle(second ? { commit: 'ab'.repeat(20) } : {})] }));
  });
  await new Promise((resolve) => { server.listen(0, '127.0.0.1', resolve); });
  port = server.address().port;
  process.env.XFN_ATTESTATION_API = `http://127.0.0.1:${port}`;
  t.after(() => { delete process.env.XFN_ATTESTATION_API; server.close(); });
  assert.deepEqual((await attestations(HASH)).map((build) => build.commit), [COMMIT, 'ab'.repeat(20)]);
});

test('what is not a release build of this repository is not counted', async (t) => {
  await t.test('unknown hash', async (t2) => {
    await github(t2, 404, { message: 'Not Found' });
    assert.deepEqual(await attestations(HASH), []);
  });
  const others = [
    ['an empty answer', {}],
    ['an attestation of another file', { attestations: [bundle({ digest: 'cd'.repeat(32) })] }],
    ['a build from another repository', { attestations: [bundle({ repository: 'https://github.com/someone/contracts' })] }],
    ['a repository whose name only begins alike', { attestations: [bundle({ repository: 'https://github.com/FortisNet/contracts-fork' })] }],
    ['a build by another workflow', { attestations: [bundle({ workflow: '.github/workflows/tests.yml' })] }],
    ['a build from a branch', { attestations: [bundle({ ref: 'refs/heads/develop' })] }],
    ['a build from another kind of tag', { attestations: [bundle({ ref: 'refs/tags/xfn-hedera-v1.0.0' })] }],
    ['source and workflow that disagree', { attestations: [bundle({ uri: `git+${REPOSITORY}@refs/heads/main` })] }],
    ['no commit', { attestations: [bundle({ commit: null })] }],
    ['a payload that is not a statement', { attestations: [{ bundle: { dsseEnvelope: { payload: 'bm90IGpzb24=' } } }] }],
    ['an attestation without its bundle', { attestations: [{ bundle: null, bundle_url: 'https://example.org/x' }] }],
  ];
  for (const [name, body] of others) {
    await t.test(name, async (t2) => {
      await github(t2, 200, body);
      assert.deepEqual(await attestations(HASH), []);
    });
  }
});

test('when GitHub cannot be asked, that is an error and not a missing attestation', async (t) => {
  await t.test('an error answer', async (t2) => {
    await github(t2, 500, {});
    await assert.rejects(attestations(HASH), (error) => error instanceof DeployError && /HTTP 500/.test(error.message));
  });
  await t.test('nothing listening', async () => {
    process.env.XFN_ATTESTATION_API = 'http://127.0.0.1:1';
    await assert.rejects(attestations(HASH), /could not be asked/).finally(() => { delete process.env.XFN_ATTESTATION_API; });
  });
});
