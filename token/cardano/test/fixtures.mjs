// Writes `lib/xfn/bridge/fixtures.ak`: transfers, their IDs and validator signatures for the Aiken tests, which cannot sign.
// Every hash here comes from the JavaScript protocol, so the tests also compare the two. Run `npm run fixtures`.
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import { Trie } from '@aiken-lang/merkle-patricia-forestry';
import { blake2b } from '@noble/hashes/blake2.js';
import { Wallet } from 'ethers';
import * as p from '../../protocol/protocol.mjs';

const hex = (bytes) => `0x${Buffer.from(bytes).toString('hex')}`;
const hash = (text) => hex(blake2b(Buffer.from(text.replaceAll('0x', ''), 'hex'), { dkLen: 32 }));
const LOCAL = p.CHAIN_IDS.cardano.mainnet;
const [B, C, ALICE, BOB, STAKE] = ['b0', 'c0', 'a1', 'b2', '57'].map((byte) => byte.repeat(28));
const spent = { id: 'ee'.repeat(32), index: 3 };
const here = hash(`71${B}`);
const token = hash(`${C}0014df1058464e`);
const remote = { chainId: 1n, bridge: p.evmParty(`0x${'1b'.repeat(20)}`), token: p.evmParty(`0x${'70'.repeat(20)}`) };
export const preimage = `0x${'5e'.repeat(32)}`;
const terms = { amount: 5_000_000n, minimumRecipientAmount: 4_900_000n, hashlock: p.hashlockOf(preimage), refundAfter: 2_000n, burnBefore: 3_000n };
const outgoing = {
  sourceChainId: LOCAL, sourceBridge: here, sourceToken: token,
  destinationChainId: remote.chainId, destinationBridge: remote.bridge, destinationToken: remote.token,
  nonce: BigInt(hash(`${spent.id}${spent.index.toString(16).padStart(8, '0')}`)),
  depositor: hash(`01${ALICE}${STAKE}`), recipient: p.evmParty(`0x${'aa'.repeat(20)}`), ...terms,
};
const incoming = {
  sourceChainId: remote.chainId, sourceBridge: remote.bridge, sourceToken: remote.token,
  destinationChainId: LOCAL, destinationBridge: here, destinationToken: token,
  nonce: 7n, depositor: p.evmParty(`0x${'aa'.repeat(20)}`), recipient: hash(`01${BOB}${STAKE}`), ...terms,
};
// Addressed to the bridge that this one replaced, from the bridge that one was paired with.
const predecessor = { bridge: hash(`71${'9b'.repeat(28)}`), counterpart: p.evmParty(`0x${'0b'.repeat(20)}`) };
const inherited = { ...incoming, sourceBridge: predecessor.counterpart, destinationBridge: predecessor.bridge, nonce: 9n };
// Attested just the same, but for another bridge here, and from another bridge there.
const elsewhere = hash(`71${'9c'.repeat(28)}`);
const strays = [
  { ...inherited, destinationBridge: elsewhere }, { ...inherited, sourceBridge: remote.bridge }, { ...inherited, sourceChainId: 2n },
  { ...inherited, sourceToken: p.evmParty(`0x${'71'.repeat(20)}`) }, { ...inherited, destinationChainId: p.CHAIN_IDS.cardano.testnet },
  { ...inherited, destinationToken: elsewhere }, { ...inherited, recipient: hash(`01${ALICE}${STAKE}`) },
  { ...inherited, minimumRecipientAmount: terms.amount + 1n },
];
// To the bridge's own address, which can hold nothing for anyone.
const toTheBridge = { ...inherited, recipient: here };
// A secret of the wrong length, whose hash a transfer could still name.
const shortPreimage = `0x${'5e'.repeat(31)}`;
const outgoingShort = { ...outgoing, hashlock: `0x${createHash('sha256').update(Buffer.from(shortPreimage.slice(2), 'hex')).digest('hex')}` };
const manyKeys = Array.from({ length: 17 }, (_, i) => new Wallet(`0x${String(101 + i).padStart(64, '0')}`).signingKey.compressedPublicKey);
const receipt = { transactionReference: `0x${'d1'.repeat(32)}`, index: 4, blockNumber: 99, blockHash: `0x${'d2'.repeat(32)}` };

const wallets = [1, 2, 3, 4, 5, 6].map((i) => new Wallet(`0x${String(i).padStart(64, '0')}`));
const groups = { a: wallets.slice(0, 3), b: wallets.slice(3) };
const EPOCH = 1;
const VALID_UNTIL = 5_000;
/** The first and the third member of a group sign. */
const signatures = (group, digest) => `[${groups[group].map((wallet, i) => (
  i === 1 ? '""' : `#"${wallet.signingKey.sign(digest).serialized.slice(2, 130)}"`)).join(', ')}]`;
const certificate = (stage, transfer, evidence, needs) => {
  const digest = p.attestationDigest({
    chainId: LOCAL, bridge: here, stage, transferId: p.transferId(transfer), evidence, epoch: EPOCH, validUntil: VALID_UNTIL,
  });
  return `Certificate { epoch: ${EPOCH}, valid_until: ${VALID_UNTIL}, signatures_a: ${needs.includes('a') ? signatures('a', digest) : '[]'}, signatures_b: ${needs.includes('b') ? signatures('b', digest) : '[]'} }`;
};
const snake = (name) => name.replace(/[A-Z]/g, (letter) => `_${letter.toLowerCase()}`);
const record = (type, value) => `${type} { ${Object.entries(value).map(([name, v]) => (
  `${snake(name)}: ${typeof v === 'string' ? `#"${v.slice(2)}"` : v}`)).join(', ')} }`;

// The hashes the EVM contract produced.
const vectors = JSON.parse(fs.readFileSync(new URL('../../protocol/vectors.json', import.meta.url), 'utf8'));
// A nonce too large for JSON's numbers is written there as hexadecimal.
const vector = ({ transferId, ...t }) => `(${record('Transfer', {
  sourceChainId: 0, sourceBridge: '', sourceToken: '', destinationChainId: 0, destinationBridge: '', destinationToken: '', nonce: 0, depositor: '',
  recipient: '', amount: 0, minimumRecipientAmount: 0, hashlock: '', refundAfter: 0, burnBefore: 0, ...t, nonce: BigInt(t.nonce),
})}, #"${transferId.slice(2)}")`;
const { attestation } = vectors;
const { receiptHash, burnEvidenceHash, supplyAfterBurn, transactionReference, index, blockNumber, blockHash } = vectors.receipt;

const constants = {
  bridge_party: `#"${here.slice(2)}"`,
  xfn_party: `#"${token.slice(2)}"`,
  outgoing: record('Transfer', outgoing),
  outgoing_id: `#"${p.transferId(outgoing).slice(2)}"`,
  incoming: record('Transfer', incoming),
  incoming_id: `#"${p.transferId(incoming).slice(2)}"`,
  receipt: record('Receipt', receipt),
  receipt_hash: `#"${p.receiptHash(receipt).slice(2)}"`,
  preimage: `#"${preimage.slice(2)}"`,
  group_a: `[${groups.a.map((w) => `#"${w.signingKey.compressedPublicKey.slice(2)}"`).join(', ')}]`,
  group_b: `[${groups.b.map((w) => `#"${w.signingKey.compressedPublicKey.slice(2)}"`).join(', ')}]`,
  lock_finalized: certificate('LOCK_FINALIZED', incoming, p.receiptHash(receipt), 'a'),
  registry_finalized: certificate('REGISTRY_FINALIZED', outgoing, p.receiptHash(receipt), 'a'),
  authorize_burn: certificate('AUTHORIZE_BURN', outgoing, p.receiptHash(receipt), 'b'),
  burn_finalized: certificate('BURN_FINALIZED', incoming, p.evidenceHash(receipt, 77), 'ab'),
  predecessor_party: `#"${predecessor.bridge.slice(2)}"`,
  predecessor_counterpart: `#"${predecessor.counterpart.slice(2)}"`,
  inherited: record('Transfer', inherited),
  inherited_id: `#"${p.transferId(inherited).slice(2)}"`,
  inherited_burn_finalized: certificate('BURN_FINALIZED', inherited, p.evidenceHash(receipt, 77), 'ab'),
  strays: `[${strays.map((t) => `(${record('Transfer', t)}, #"${p.transferId(t).slice(2)}", ${certificate('BURN_FINALIZED', t, p.evidenceHash(receipt, 77), 'ab')})`).join(', ')}]`,
  stray_to_the_bridge: `(${record('Transfer', toTheBridge)}, #"${p.transferId(toTheBridge).slice(2)}", ${certificate('BURN_FINALIZED', toTheBridge, p.evidenceHash(receipt, 77), 'ab')})`,
  short_preimage: `#"${shortPreimage.slice(2)}"`,
  outgoing_short: record('Transfer', outgoingShort),
  outgoing_short_id: `#"${p.transferId(outgoingShort).slice(2)}"`,
  authorize_burn_short: certificate('AUTHORIZE_BURN', outgoingShort, p.receiptHash(receipt), 'b'),
  many_keys: `[${manyKeys.map((key) => `#"${key.slice(2)}"`).join(', ')}]`,
  refund_finalized: certificate('REFUND_FINALIZED', incoming, p.receiptHash(receipt), 'ab'),
  evm_transfers: `[${Object.entries(vectors).filter(([, v]) => v.hashlock).map(([, v]) => vector(v)).join(', ')}]`,
  evm_receipt: `(${record('Receipt', { transactionReference, index, blockNumber, blockHash })}, #"${receiptHash.slice(2)}", ${supplyAfterBurn}, #"${burnEvidenceHash.slice(2)}")`,
  evm_attestation: `(${attestation.saltChainId}, #"${attestation.salt.slice(2)}", #"${attestation.transferId.slice(2)}", #"${vectors.receipt.burnEvidenceHash.slice(2)}", ${attestation.epoch}, ${attestation.validUntil}, #"${attestation.saltDigest.slice(2)}")`,
};
fs.writeFileSync(new URL('../lib/xfn/bridge/fixtures.ak', import.meta.url), `//// Written by \`test/fixtures.mjs\`; do not edit. Only the tests use it.

use xfn/bridge/protocol.{Certificate, Receipt, Transfer}

${Object.entries(constants).map(([name, value]) => `pub const ${name} = ${value}`).join('\n\n')}
`);

// ---------------------------------------------------------------- the token's record of mints
// The controller's tests cannot compute the proofs that a second mint is new. These are for a second transfer after
// the one the tests mint first: once with a burn of its own, and once with the burn that was minted already.
const word = (number) => number.toString(16).padStart(64, '0');
const burnOf = (reference) => hash(`${word(1)}${reference}${word(4)}`).slice(2);
const [firstId, secondId] = ['1d', '2d'].map((byte) => byte.repeat(32));
const [firstBurn, secondBurn] = ['d1', 'd2'].map((byte) => burnOf(byte.repeat(32)));
const bytes = (text) => Buffer.from(text, 'hex');
const after = async (...mints) => {
  const trie = new Trie();
  const proofs = [];
  for (const [id, burn] of mints) {
    for (const [key, value] of [[`00${id}`, burn], [`01${burn}`, id]]) {
      // A key that is there already cannot be inserted; its proof is then one that it is there.
      try { await trie.insert(bytes(key), bytes(value)); } catch { /* the script refuses it too */ }
      proofs.push((await trie.prove(bytes(key))).toAiken());
    }
  }
  return { root: trie.hash.toString('hex'), proofs: `[${proofs.slice(-2).join(', ')}]` };
};
const once = await after([firstId, firstBurn]);
const twice = await after([firstId, firstBurn], [secondId, secondBurn]);
const sameBurn = await after([firstId, firstBurn], [secondId, firstBurn]);
fs.writeFileSync(new URL('../lib/xfn/token/fixtures.ak', import.meta.url), `//// Written by \`test/fixtures.mjs\`; do not edit. Only the tests use it.

use aiken/merkle_patricia_forestry.{${['Branch', 'Fork', 'Leaf', 'Neighbor'].filter((name) => (twice.proofs + sameBurn.proofs).includes(`${name} {`)).join(', ')}}

/// The record after the first mint of the tests.
pub const minted_once = #"${once.root}"

/// The record after a second transfer with a burn of its own, and the proofs that both were new.
pub const minted_twice = #"${twice.root}"

pub const second_proofs = ${twice.proofs}

/// For a second transfer that names the burn of the first: its own proof is good, the burn's cannot be.
pub const same_burn_proofs = ${sameBurn.proofs}
`);
