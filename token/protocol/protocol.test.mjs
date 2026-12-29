import assert from 'node:assert/strict';
import fs from 'node:fs';
import test from 'node:test';
import { Wallet, recoverAddress } from 'ethers';
import * as p from './protocol.mjs';

const vectors = JSON.parse(fs.readFileSync(new URL('./vectors.json', import.meta.url), 'utf8'));
const { receipt, attestation, ...transfers } = vectors;

test('transfer IDs match the EVM bridge', () => {
  assert.equal(Object.keys(transfers).length, 8);
  for (const [name, t] of Object.entries(transfers)) {
    assert.equal(p.transferId(t), t.transferId, name);
    assert.equal(p.transferId(p.decodeTransfer(p.encodeTransfer(t))), t.transferId, name);
  }
  assert.throws(() => p.decodeTransfer('0x00'));
});

test('receipts and digests match the EVM bridge', () => {
  assert.equal(p.receiptHash(receipt), receipt.receiptHash);
  const evidence = p.evidenceHash(receipt, receipt.supplyAfterBurn);
  assert.equal(evidence, receipt.burnEvidenceHash);
  const common = { ...attestation, stage: 'BURN_FINALIZED', evidence };
  assert.equal(p.attestationDigest({ ...common, chainId: 1, bridge: attestation.evmBridge }), attestation.evmDigest);
  assert.equal(p.attestationDigest({ ...common, chainId: attestation.saltChainId, bridge: attestation.salt }), attestation.saltDigest);
  assert.throws(() => p.attestationDigest({ ...common, chainId: 1, bridge: '0x12' }));
});

test('parties follow ChainTypes', () => {
  const account = `0x${'33'.repeat(20)}`;
  assert.equal(p.taggedParty(account, 7), transfers.ethereum_to_xrpl.recipient);
  assert.equal(p.taggedParty(account, 0), `0x01${'0'.repeat(22)}${'33'.repeat(20)}`);
  assert.equal(p.evmParty(`0x${'11'.repeat(20)}`), transfers.ethereum_to_xrpl.depositor);
  for (const tag of [-1, 2 ** 32, 1.5, '7']) assert.throws(() => p.taggedParty(account, tag));
  const cases = [
    [p.taggedParty(account), true, true, true], [p.taggedParty(account, 7), false, true, true],
    [`0x${'0'.repeat(64)}`, false, false, false], [`0x09${'0'.repeat(62)}`, false, true, false],
    [`0x00000007${'0'.repeat(16)}${'33'.repeat(20)}`, false, true, false], ['0x12', false, false, false],
  ];
  for (const [party, ...expected] of cases) {
    assert.deepEqual([p.EVM, p.RAW32, p.TAGGED20].map((t) => p.isValidParty(party, t)), expected, party);
  }
});

test('chain IDs are the ones in the vectors', () => {
  assert.equal(p.CHAIN_IDS.stellar.mainnet, BigInt(transfers.ethereum_to_stellar.destinationChainId));
  assert.equal(p.CHAIN_IDS.cardano.mainnet, BigInt(transfers.ethereum_to_cardano.destinationChainId));
  assert.equal(p.CHAIN_IDS.xrpl.mainnet, BigInt(transfers.ethereum_to_xrpl.destinationChainId));
});

test('signatures are ordered by address', () => {
  const wallets = Array.from({ length: 5 }, () => Wallet.createRandom());
  const digest = attestation.evmDigest;
  const signers = p.signDigest(digest, wallets).map((s) => BigInt(recoverAddress(digest, s)));
  assert.deepEqual(signers, wallets.map((w) => BigInt(w.address)).sort((a, b) => (a < b ? -1 : 1)));
});
