import assert from 'node:assert/strict';
import test from 'node:test';
import * as x from '../src/xfn.mjs';
import { DAY, Network, UNIT } from './network.mjs';

const { proposals } = x.controller;
const propose = async (n, proposal, admin = n.admin) => n.send(await x.controller.propose({ admin, mint: n.mint, proposal }));
const activate = async (n, proposal, more = {}) => n.send(await x.controller.activate({ caller: n.stranger, mint: n.mint, proposal, payer: n.admin, ...more }));

test('initialize takes over the token and mints the genesis supply once', async () => {
  const n = await (await Network.start()).withToken();
  const [authority, config] = [n.data(n.mint).slice(4, 36), await n.config()];
  assert.deepEqual(Buffer.from(authority).toString('hex'), x.partyOf(await x.configOf(n.mint)).slice(2));
  assert.equal(n.data(n.mint)[46], 0, 'no freeze authority');
  assert.equal(n.supply(), 10_000_000n * UNIT);
  assert.equal(await n.balance(n.admin), 9_999_000n * UNIT);
  assert.deepEqual([config.admin, config.pauser, config.bridgeMinter, config.maxBridgeMint], [n.admin, n.admin, x.NONE, 1_000_000n * UNIT]);
  await assert.rejects(n.initializeToken(n.mint), /already in use/);
});

test('initialize refuses other tokens and too much supply', async () => {
  const n = await Network.start();
  await assert.rejects(n.initializeToken(await n.createMint(true)), /InvalidToken/);
  const mint = await n.createMint();
  await assert.rejects(n.initializeToken(mint, { genesisSupply: 2_000_000_001n * UNIT }), /CapExceeded/);
  // Whoever is not the token's mint authority cannot set it up first.
  await assert.rejects(n.initializeToken(mint, { mintAuthority: n.stranger }), /owner does not match|custom program error: 0x4/);
});

test('only the administrator governs', async () => {
  const n = await (await Network.start()).withToken();
  const { mint, stranger: admin } = n;
  for (const instruction of [
    x.controller.propose({ admin, mint, proposal: proposals.admin(admin) }), x.controller.lowerMaxBridgeMint({ admin, mint, limit: 1n }),
    x.controller.clearBridgeMinter({ admin, mint }), x.controller.setPauser({ admin, mint, pauser: admin }), x.controller.unpause({ admin, mint }),
    x.controller.setBridgeFee({ admin, mint, feeBps: 0 }),
  ]) await assert.rejects(n.send(await instruction), /NotAdmin/);
  await assert.rejects(n.send(await x.controller.pause({ caller: admin, mint })), /NotAdminOrPauser/);
});

test('proposals are checked, wait two days, expire and can be cancelled', async () => {
  const n = await (await Network.start()).withToken();
  await assert.rejects(propose(n, proposals.maxBridgeMint(1n)), /InvalidProposal/);
  await assert.rejects(propose(n, proposals.maxBridgeMint(2_000_000_001n * UNIT)), /InvalidProposal/);
  await assert.rejects(propose(n, proposals.admin(n.admin)), /InvalidProposal/);
  await assert.rejects(propose(n, proposals.bridgeMinter(n.stranger)), /InvalidProposal/, 'a wallet cannot be the bridge');
  for (const chain of [[0n, 1], [5n, 0], [5n, 2], [5n, 4], [2n ** 32n, 1]]) await assert.rejects(propose(n, proposals.chain(...chain)), /InvalidChain/);
  const limit = proposals.maxBridgeMint(2_000_000n * UNIT);
  await propose(n, limit);
  n.wait(2n * DAY - 1n);
  await assert.rejects(activate(n, limit), /ProposalNotReady/);
  n.wait(1n);
  await activate(n, limit);
  assert.equal((await n.config()).maxBridgeMint, 2_000_000n * UNIT);
  await assert.rejects(activate(n, limit), /AccountNotInitialized/);

  const higher = proposals.maxBridgeMint(3_000_000n * UNIT);
  await propose(n, higher);
  n.wait(9n * DAY + 1n);
  await assert.rejects(activate(n, higher), /ProposalExpired/);
  await propose(n, higher); // replaces the expired one
  await n.send(await x.controller.setPauser({ admin: n.admin, mint: n.mint, pauser: n.pauser }));
  await assert.rejects(n.send(await x.controller.cancel({ caller: n.stranger, mint: n.mint, proposal: higher, payer: n.admin })), /NotAdminOrPauser/);
  await assert.rejects(n.send(await x.controller.cancel({ caller: n.pauser, mint: n.mint, proposal: higher, payer: n.pauser })), /ConstraintAddress/);
  await n.send(await x.controller.cancel({ caller: n.pauser, mint: n.mint, proposal: higher, payer: n.admin }));
  await assert.rejects(activate(n, higher), /AccountNotInitialized/);
});

test('a chain is registered once', async () => {
  const n = await (await Network.start()).withToken();
  const chain = proposals.chain(5n, 1);
  await propose(n, chain);
  n.wait(2n * DAY);
  await activate(n, chain);
  await propose(n, chain);
  n.wait(2n * DAY);
  await assert.rejects(activate(n, chain), /already in use/);
});

test('a handover leaves the old administrator nothing', async () => {
  const n = await (await Network.start()).withToken();
  await propose(n, proposals.admin(n.admin2));
  await propose(n, proposals.maxBridgeMint(2_000_000n * UNIT));
  n.wait(2n * DAY);
  await assert.rejects(activate(n, proposals.admin(n.admin2)), /NotAdmin/);
  await assert.rejects(activate(n, proposals.admin(n.admin2), { newAdmin: n.stranger }), /NotAdmin/);
  await activate(n, proposals.admin(n.admin2), { newAdmin: n.admin2 });
  const config = await n.config();
  assert.deepEqual([config.admin, config.pauser], [n.admin2, n.admin2]);
  await assert.rejects(activate(n, proposals.maxBridgeMint(2_000_000n * UNIT)), /ProposalVoid/);
  await assert.rejects(n.send(await x.controller.pause({ caller: n.admin, mint: n.mint })), /NotAdminOrPauser/);
});

test('the bridge fee needs a treasury with a token account and is at most 2%', async () => {
  const n = await (await Network.start()).withToken();
  const set = async (feeBps, treasury) => n.send(await x.controller.setBridgeFee({ admin: n.admin, mint: n.mint, feeBps, treasury }));
  await assert.rejects(set(201, n.treasury), /FeeTooHigh/);
  await assert.rejects(set(1), /TreasuryRequired/);
  await assert.rejects(set(1, n.stranger), /AccountNotInitialized/);
  await set(200, n.treasury);
  await set(0);
});
