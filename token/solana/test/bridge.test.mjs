import assert from 'node:assert/strict';
import test from 'node:test';
import { hexlify, randomBytes, toBeHex } from 'ethers';
import * as p from '../../protocol/protocol.mjs';
import * as x from '../src/xfn.mjs';
import { DAY, LOCAL, Network, REMOTE, UNIT, receipt, remote, wallets } from './network.mjs';

const start = async (options) => (await Network.start()).withBridge(options);

test('XFN goes to the other chain, with the largest groups', async () => {
  const n = await start({ quorum: 16 });
  const out = await n.lock(100n * UNIT);
  assert.equal(p.transferId(out.transfer), out.id);
  assert.equal(await n.balance(n.alice), 900n * UNIT);
  await assert.rejects(n.refund(out), /InvalidDeadline/);
  await assert.rejects(n.burn({ ...out, registry: toBeHex(1, 32) }), /InvalidState/);
  await n.process(out);
  assert.equal(n.deposit(out.deposit).status, 'processing');
  n.wait(3600n);
  await assert.rejects(n.refund(out), /InvalidDeadline/, 'only after the last deadline once it is in progress');
  await assert.rejects(n.burn(out, { a: 16, b: 15 }), /InvalidCertificate/, 'group A cannot stand in for group B');
  await assert.rejects(n.burn(out, { preimage: hexlify(randomBytes(32)) }), /InvalidPreimage/);
  await n.burn(out);
  assert.equal(n.supply(), 9_999_900n * UNIT);
  assert.deepEqual([n.state().totalLocked, n.state().totalBurned], [0n, 100n * UNIT]);
  await assert.rejects(n.burn(out), /InvalidState/);
  n.wait(DAY);
  await assert.rejects(n.refund(out), /InvalidState/);
});

test('XFN comes from the other chain, with the largest groups', async (t) => {
  const n = await start({ quorum: 16 });
  const transfer = n.incoming(250n * UNIT);
  const id = await n.register(transfer);
  await assert.rejects(n.register(transfer), /already in use/);
  await assert.rejects(n.mintTransfer(id, { a: 15 }), /InvalidCertificate/);
  await assert.rejects(n.mintTransfer(id, { b: 15 }), /InvalidCertificate/);
  const burnReceipt = receipt();
  await n.mintTransfer(id, { burnReceipt });
  assert.equal(await n.balance(n.bob), 250n * UNIT);
  assert.equal(n.supply(), 10_000_250n * UNIT);
  assert.equal(x.readRegistration(n.data(await x.registrationOf(n.bridge.address, id))).status, 'minted');
  await assert.rejects(n.mintTransfer(id), /InvalidState/);
  await assert.rejects(n.mintTransfer(await n.register(n.incoming(UNIT)), { burnReceipt }), /already in use/, 'one burn is minted once');
  t.diagnostic(`largest transaction ${n.most.bytes} bytes, most work ${n.most.units} units`);
  assert.ok(n.most.units < 400_000n);
});

test('lock refuses what could not arrive', async () => {
  const n = await start({ size: 1, quorum: 1 });
  for (const [more, reason] of [
    [{ recipient: hexlify(randomBytes(32)) }, /InvalidRecipient/], [{ recipient: remote.bridge }, /InvalidRecipient/], [{ recipient: remote.token }, /InvalidRecipient/],
    [{ minimumRecipientAmount: UNIT + 1n }, /InvalidAmount/], [{ hashlock: toBeHex(0, 32) }, /InvalidHashlock/], [{ refundAfter: n.now() }, /InvalidDeadline/],
    [{ burnBefore: n.now() + 3600n }, /InvalidDeadline/],
  ]) await assert.rejects(n.lock(UNIT, more), reason);
  await assert.rejects(n.lock(0n), /InvalidAmount/);
  await assert.rejects(n.lock(1_001n * UNIT), /insufficient funds/);
  await n.lock(UNIT, { sequence: 7n });
  await assert.rejects(n.lock(UNIT, { sequence: 7n }), /already in use/);
});

test('refunds in full after the deadline, once', async () => {
  const n = await start({ size: 1, quorum: 1 });
  const [untouched, stuck] = [await n.lock(50n * UNIT), await n.lock(50n * UNIT)];
  await n.process(stuck);
  n.wait(3600n);
  await n.refund(untouched);
  assert.equal(await n.balance(n.alice), 950n * UNIT);
  await assert.rejects(n.refund(untouched), /InvalidState/);
  await assert.rejects(n.process(untouched), /InvalidState/);
  n.wait(3600n);
  await assert.rejects(n.burn(stuck), /InvalidDeadline/);
  await n.refund(stuck);
  assert.equal(await n.balance(n.alice), 1_000n * UNIT);
});

test('certificates count each validator of the right group once, for one step, until they expire', async () => {
  const n = await start({ size: 3, quorum: 2 });
  const out = await n.lock(UNIT);
  const registryReceipt = receipt();
  const evidence = p.receiptHash(registryReceipt);
  const attest = (more = {}) => n.bridge.attestation({ state: n.state(), stage: 'REGISTRY_FINALIZED', id: out.id, evidence, validUntil: n.now() + 100n, ...more });
  const sign = (a, wallet, index, groupB = false) => ({ groupB, index, signature: p.signDigest(a.digest, [wallet])[0] });
  const certify = (attestation, ...signatures) => n.send(n.bridge.certify({ payer: n.relayer, attestation, signatures }));
  const use = (attestation) => n.send(n.bridge.markProcessing({ deposit: out.deposit, registryReceipt, certificate: attestation.address, certificatePayer: n.relayer }));
  const [[a0, a1], [b0, b1]] = n.groups;

  const good = await attest();
  await assert.rejects(certify(good), /InvalidSignature/, 'an empty certificate');
  await assert.rejects(certify(good, sign(good, a1, 0)), /InvalidSignature/, 'another member\'s place');
  await assert.rejects(certify(good, sign(good, b0, 0)), /InvalidSignature/, 'a member of the other group');
  await assert.rejects(certify(good, sign(good, a0, 3)), /InvalidSignature/, 'a place that does not exist');
  await certify(good, sign(good, a0, 0), sign(good, a0, 0));
  await certify(good, sign(good, a0, 0), sign(good, b0, 0, true), sign(good, b1, 1, true));
  await assert.rejects(use(good), /InvalidCertificate/, 'one signer of group A, however often');
  await assert.rejects(n.send(n.bridge.closeCertificate({ certificate: good.address, certificatePayer: n.relayer })), /CertificateInUse/);

  const other = await attest({ stage: 'LOCK_FINALIZED' });
  await certify(other, sign(other, a0, 0), sign(other, a1, 1));
  await assert.rejects(use(other), /InvalidCertificate/, 'a certificate for another step');
  const late = await attest({ validUntil: n.now() - 1n });
  await assert.rejects(certify(late, sign(late, a0, 0)), /InvalidCertificate/);
  const wrong = { ...good, epoch: 2n };
  await assert.rejects(certify(wrong, sign(good, a0, 0)), /InvalidCertificate/);

  await certify(good, sign(good, a1, 1));
  n.wait(101n);
  await assert.rejects(use(good), /InvalidCertificate/, 'an expired certificate');
  await assert.rejects(n.send(n.bridge.closeCertificate({ certificate: good.address, certificatePayer: n.stranger })), /ConstraintAddress/);
  await n.send(n.bridge.closeCertificate({ certificate: good.address, certificatePayer: n.relayer }));
  assert.equal(n.data(good.address), null);
  await n.process(out, 2);
});

test('incoming transfers must be complete and for this pair', async () => {
  const n = await start({ size: 1, quorum: 1 });
  for (const more of [
    { sourceChainId: 5n }, { sourceBridge: remote.token }, { sourceToken: remote.bridge }, { destinationChainId: 5n }, { destinationBridge: remote.bridge },
    { destinationToken: remote.bridge }, { depositor: hexlify(randomBytes(32)) }, { amount: 0n }, { amount: 2_000_000_001n * UNIT },
    { minimumRecipientAmount: 2n * UNIT }, { hashlock: toBeHex(0, 32) }, { burnBefore: 1n },
  ]) await assert.rejects(n.register(n.incoming(UNIT, more)), /InvalidTransfer/, JSON.stringify(Object.keys(more)));
  await assert.rejects(n.register(n.incoming(UNIT, { refundAfter: n.now() })), /InvalidDeadline/);
  await assert.rejects(n.register(n.incoming(2_000_000_000n * UNIT)), /CapExceeded/);
  for (const recipient of [n.bridge.address, x.TOKEN_PROGRAM, n.mint, await x.tokenAccountOf(n.mint, n.alice)]) {
    await assert.rejects(n.register(n.incoming(UNIT, { recipient: x.partyOf(recipient) })), /InvalidRecipient/);
  }
  // A wallet nobody ever used can receive: the relayer creates its token account.
  const fresh = await n.account(0n);
  const id = await n.register(n.incoming(UNIT, { recipient: x.partyOf(fresh) }));
  await assert.rejects(n.mintTransfer(id, { recipient: n.bob }), /ConstraintHasOne/, 'nobody else can be paid');
  await n.mintTransfer(id, { recipient: fresh });
  assert.equal(await n.balance(fresh), UNIT);
});

test('the controller limits, charges, pauses and dismisses the bridge', async () => {
  const n = await start({ size: 1, quorum: 1 });
  const { admin, mint } = n;
  const [paused, strict, large, last] = [
    await n.register(n.incoming(UNIT)), await n.register(n.incoming(UNIT, { minimumRecipientAmount: UNIT })), await n.register(n.incoming(1_000_001n * UNIT)),
    await n.register(n.incoming(UNIT)),
  ];
  await n.send(await x.controller.pause({ caller: admin, mint }));
  await assert.rejects(n.mintTransfer(paused), /BridgePaused/);
  await n.send(await x.controller.unpause({ admin, mint }));
  await n.send(await x.controller.setBridgeFee({ admin, mint, feeBps: 100, treasury: n.treasury }));
  await assert.rejects(n.mintTransfer(paused), /TreasuryRequired/);
  await n.mintTransfer(paused, { treasury: n.treasury });
  assert.deepEqual([await n.balance(n.bob), await n.balance(n.treasury)], [UNIT * 99n / 100n, UNIT / 100n]);
  await assert.rejects(n.mintTransfer(strict, { treasury: n.treasury }), /MinimumNotMet/);
  await n.send(await x.controller.setBridgeFee({ admin, mint, feeBps: 0 }));
  await n.mintTransfer(strict);
  await assert.rejects(n.mintTransfer(large), /AmountAboveLimit/);
  await n.send(await x.controller.lowerMaxBridgeMint({ admin, mint, limit: UNIT - 1n }));
  await assert.rejects(n.mintTransfer(last), /AmountAboveLimit/);
  const locked = await n.lock(UNIT);
  await n.process(locked);
  await n.send(await x.controller.clearBridgeMinter({ admin, mint }));
  await assert.rejects(n.mintTransfer(last), /NotBridge/);
  await assert.rejects(n.burn(locked), /NotBridge/);
  n.wait(7200n);
  await n.refund(locked);
  assert.equal(n.supply(), await n.balance(admin) + await n.balance(n.alice) + await n.balance(n.bob) + await n.balance(n.treasury));
});

test('a second bridge has no power until governance appoints it', async () => {
  const n = await start({ size: 1, quorum: 1 });
  const setup = async (creator) => {
    const bridge = await x.Bridge.at(n.mint, creator);
    await n.send(bridge.initialize({ localChainId: LOCAL, counterpartChainId: REMOTE, validators: n.validators() }));
    return bridge;
  };
  const first = n.bridge;
  n.bridge = await setup(n.stranger);
  assert.notEqual(n.bridge.address, first.address);
  assert.equal(n.state().admin, n.admin, 'whoever creates it, the token\'s administrator governs it');
  await assert.rejects(n.register(n.incoming(UNIT)), /NotPaired/);
  await n.send(await n.bridge.setCounterpart({ admin: n.admin, counterpartChainId: REMOTE, ...remote }));
  await assert.rejects(n.mintTransfer(await n.register(n.incoming(UNIT))), /NotBridge/);
});

test('a bridge is set up with sound settings and paired once', async () => {
  const n = await start({ size: 1, quorum: 1 });
  const [[a], [b]] = [wallets(1), wallets(1)];
  const make = async (more) => (await x.Bridge.at(n.mint, n.deployer, 9)).initialize({
    localChainId: LOCAL, counterpartChainId: REMOTE, validators: n.validators([[a], [b]], 1), ...more,
  });
  const bad = (groups, quorum = 1) => ({ validators: n.validators(groups, quorum) });
  const zero = { address: `0x${'0'.repeat(40)}` };
  for (const more of [
    { localChainId: 1n }, { counterpartChainId: 0n }, { counterpartChainId: LOCAL }, bad([[a], [a]]), bad([[a, a], [b]]), bad([[zero], [b]]), bad([[a], [b]], 0),
    bad([[a], [b]], 2), bad([[], [b]]), bad([wallets(17), [b]]),
  ]) await assert.rejects(n.send(await make(more)), /InvalidConfiguration/);
  await assert.rejects(n.send(await n.bridge.setCounterpart({ admin: n.admin, counterpartChainId: REMOTE, ...remote })), /InvalidConfiguration/);
  const unregistered = await make({ counterpartChainId: 5n });
  await n.send(unregistered);
  const other = await x.Bridge.at(n.mint, n.deployer, 9);
  await assert.rejects(n.send(await other.setCounterpart({ admin: n.admin, counterpartChainId: 5n, ...remote })), /AccountNotInitialized/);
});

test('rotation waits two days and ends old certificates', async () => {
  const n = await start({ size: 2, quorum: 2 });
  const propose = async (proposal, admin = n.admin) => n.send(await n.bridge.propose({ admin, proposal }));
  const activate = async (proposal, more = {}) => n.send(await n.bridge.activate({ proposal, payer: n.admin, ...more }));
  const next = [wallets(16), wallets(16)];
  const proposal = x.Bridge.proposals.validators(n.validators(next, 16));
  await assert.rejects(propose(proposal, n.stranger), /NotAdmin/);
  await propose(proposal);
  const out = await n.lock(UNIT, { refundAfter: n.now() + 9n * DAY, burnBefore: n.now() + 10n * DAY });
  const registryReceipt = receipt();
  const old = await n.certify('REGISTRY_FINALIZED', out.id, p.receiptHash(registryReceipt), 2, 0, { validUntil: n.now() + 5n * DAY });
  await assert.rejects(activate(proposal), /ProposalNotReady/);
  n.wait(2n * DAY);
  await activate(proposal);
  await assert.rejects(n.send(n.bridge.markProcessing({ deposit: out.deposit, registryReceipt, ...old })), /InvalidCertificate/);
  await n.send(n.bridge.closeCertificate(old));
  Object.assign(n, { groups: next, quorum: 16 });
  await n.process(out);

  await propose(x.Bridge.proposals.admin(n.admin2));
  await propose(proposal);
  n.wait(2n * DAY);
  await assert.rejects(activate(x.Bridge.proposals.admin(n.admin2)), /NotAdmin/);
  await activate(x.Bridge.proposals.admin(n.admin2), { newAdmin: n.admin2 });
  await assert.rejects(activate(proposal), /ProposalVoid/);
  await assert.rejects(n.send(n.bridge.setGuardian({ admin: n.admin, guardian: n.admin })), /NotAdmin/);
  await n.send(n.bridge.setGuardian({ admin: n.admin2, guardian: n.pauser }));
  await assert.rejects(n.send(await n.bridge.cancel({ caller: n.admin, proposal, payer: n.admin })), /NotAdminOrGuardian/);
  await n.send(await n.bridge.cancel({ caller: n.pauser, proposal, payer: n.admin }));
});

test('only XFN that is not locked can be recovered', async () => {
  const n = await start({ size: 1, quorum: 1 });
  await n.lock(10n * UNIT);
  const recover = async (admin = n.admin) => n.send(await n.bridge.recoverExcess({ admin, recipientToken: await x.tokenAccountOf(n.mint, n.treasury) }));
  await assert.rejects(recover(), /InvalidAmount/);
  await n.send(await x.transferXfn({ mint: n.mint, from: n.alice, to: n.bridge.vault, amount: 3n * UNIT }));
  await assert.rejects(recover(n.stranger), /NotAdmin/);
  await recover();
  assert.equal(await n.balance(n.treasury), 3n * UNIT);
  assert.equal(n.number(n.bridge.vault, 64), 10n * UNIT);
});
