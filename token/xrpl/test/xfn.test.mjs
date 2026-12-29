import assert from 'node:assert/strict';
import fs from 'node:fs';
import test from 'node:test';
import { Wallet, decodeAccountID, decodeMPTokenMetadata, validate } from 'xrpl';
import * as p from '../../protocol/protocol.mjs';
import { readOptions } from '../deploy/deploy.mjs';
import * as x from '../src/xfn.mjs';

const account = () => Wallet.generate().classicAddress;
const [issuer, alice, bob] = [account(), account(), account()];
const hexOf = (address) => Buffer.from(decodeAccountID(address)).toString('hex').toUpperCase();
const issuanceId = `00000004${hexOf(issuer)}`;
const evm = (byte) => p.evmParty(`0x${byte.repeat(20)}`);
const remote = { chainId: 1, chainType: p.EVM, bridge: evm('b1'), token: evm('70') };
const r = x.route({ chainId: p.CHAIN_IDS.xrpl.mainnet, issuer, issuanceId, remote });
const secret = `0x${'5e'.repeat(32)}`;
const outgoing = {
  sender: alice, sequence: 12, recipient: evm('aa'), amount: 5_000_000n, hashlock: p.hashlockOf(secret), refundAfter: 1_800_000_000, burnBefore: 1_800_003_600,
};
const HASH = { hash: 'AB'.repeat(32), ledger_hash: 'CD'.repeat(32), ledger_index: 100, validated: true };
const node = (kind, LedgerEntryType, fields) => ({ [kind]: { LedgerEntryType, ...fields } });
const entry = (tx, ...nodes) => ({ ...HASH, tx_json: tx, meta: { TransactionResult: 'tesSUCCESS', AffectedNodes: nodes } });
const lockEntry = () => entry(structuredClone(x.lock(r, outgoing).transaction), node('CreatedNode', 'Escrow', {}));

test('names accounts like ChainTypes, with and without a tag', () => {
  assert.deepEqual(x.accountOf(x.partyOf(bob, 7)), { address: bob, tag: 7 });
  assert.deepEqual(x.accountOf(x.partyOf(bob, 0)), { address: bob, tag: 0 });
  assert.deepEqual(x.accountOf(x.partyOf(bob)), { address: bob });
  assert.throws(() => x.partyOf('rNope'));
  assert.throws(() => x.accountOf(`0x${'0'.repeat(64)}`));
  assert.throws(() => x.route({ chainId: 5, issuer: bob, issuanceId, remote }), /not this issuer/);
});

test('the token has no power over its holders', () => {
  const tx = x.issuanceCreate(issuer);
  validate(tx);
  assert.equal(tx.Flags, 0x08 | 0x10 | 0x20); // escrow, trade, transfer; not lock, authorize or clawback
  assert.equal(tx.MaximumAmount, '2000000000000000');
  assert.equal(tx.TransferFee, undefined);
  assert.equal(decodeMPTokenMetadata(tx.MPTokenMetadata).ticker, 'XFN');
  assert.ok(tx.MPTokenMetadata.length / 2 <= 1024);
});

test('the signer quorum always includes both groups\' quorums', () => {
  const group = (n) => Array.from({ length: n }, account);
  for (let a = 1; a <= 5; a++) for (let b = 1; b <= 5; b++) for (let qa = 1; qa <= a; qa++) for (let qb = 1; qb <= b; qb++) {
    const { SignerQuorum: quorum } = x.signerList(issuer, { groupA: group(a), quorumA: qa, groupB: group(b), quorumB: qb });
    assert.ok(quorum <= a + b, 'reachable');
    for (let fromA = 0; fromA <= a; fromA++) for (let fromB = 0; fromB <= b; fromB++) {
      if (fromA + fromB >= quorum) assert.ok(fromA >= qa && fromB >= qb, `${qa}/${a} ${qb}/${b}: ${fromA}+${fromB}`);
    }
  }
  const [a, b] = [group(3), group(3)];
  assert.equal(x.signerList(issuer, { groupA: a, quorumA: 2, groupB: b, quorumB: 2 }).SignerQuorum, 5);
  for (const bad of [{ groupA: a, groupB: [a[0]] }, { groupA: a, groupB: [issuer] }, { groupA: a, groupB: group(30) },
    { groupA: a, groupB: b, quorumA: 4 }, { groupA: a, groupB: b, quorumA: 0 }, { groupA: a, groupB: b, quorumA: Number.NaN }]) {
    assert.throws(() => x.signerList(issuer, { quorumA: 1, quorumB: 1, ...bad }));
  }
});

test('builds an escrow that is the transfer', () => {
  const { transaction, transfer, id } = x.lock(r, outgoing);
  validate(transaction);
  assert.equal(transaction.Destination, issuer);
  assert.equal(transaction.CancelAfter, 1_800_003_600 - 946_684_800);
  assert.deepEqual(x.verifyLock(r, lockEntry()).transfer, transfer);
  assert.equal(x.verifyLock(r, lockEntry()).id, id);
  assert.notEqual(x.lock(r, { ...outgoing, sequence: 13 }).id, id);
  for (const change of [{ amount: 0 }, { amount: p.MAX_SUPPLY + 1n }, { minimumRecipientAmount: 5_000_001n }, { recipient: remote.bridge },
    { recipient: remote.token }, { recipient: x.partyOf(bob, 7) }, { hashlock: `0x${'0'.repeat(64)}` }, { burnBefore: 1_800_000_000 }]) {
    assert.throws(() => x.lock(r, { ...outgoing, ...change }), undefined, Object.keys(change)[0]);
  }
});

test('validators refuse an escrow that is anything else', () => {
  const tampered = {
    'not validated': (e) => { e.validated = false; },
    failed: (e) => { e.meta.TransactionResult = 'tecNO_PERMISSION'; },
    'another type': (e) => { e.tx_json.TransactionType = 'Payment'; },
    'another destination': (e) => { e.tx_json.Destination = bob; },
    'another amount': (e) => { e.tx_json.Amount.value = '4999999'; },
    'another token': (e) => { e.tx_json.Amount.mpt_issuance_id = `00000005${hexOf(issuer)}`; },
    XRP: (e) => { e.tx_json.Amount = '5000000'; },
    'another hashlock': (e) => { e.tx_json.Condition = `A0258020${'11'.repeat(32)}810120`; },
    'no hashlock': (e) => { delete e.tx_json.Condition; },
    'a later deadline': (e) => { e.tx_json.CancelAfter += 1; },
    'no deadline': (e) => { delete e.tx_json.CancelAfter; },
    'a start time': (e) => { e.tx_json.FinishAfter = 1; },
    'another sender': (e) => { e.tx_json.Account = bob; },
    'another sequence': (e) => { e.tx_json.Sequence = 13; },
    'no memo': (e) => { delete e.tx_json.Memos; },
    'two memos': (e) => { e.tx_json.Memos.push(e.tx_json.Memos[0]); },
    'a short memo': (e) => { e.tx_json.Memos[0].Memo.MemoData = 'AB'; },
    'no escrow': (e) => { e.meta.AffectedNodes = []; },
  };
  for (const [name, change] of Object.entries(tampered)) {
    const e = lockEntry();
    change(e);
    assert.throws(() => x.verifyLock(r, e), undefined, name);
  }
  const elsewhere = x.route({ chainId: p.CHAIN_IDS.xrpl.testnet, issuer, issuanceId, remote });
  assert.throws(() => x.verifyLock(elsewhere, lockEntry()), /Not from this ledger/);
});

test('evidence of a burn needs the right escrow and a lower supply', () => {
  const locked = x.verifyLock(r, lockEntry());
  const burn = (change = () => {}) => {
    const e = entry(
      x.burn({ account: bob, sender: alice, sequence: 12, preimage: secret }),
      node('DeletedNode', 'Escrow', { FinalFields: { Amount: x.xfn(issuanceId, 5_000_000) } }),
      node('ModifiedNode', 'MPTokenIssuance', { FinalFields: { OutstandingAmount: '95' }, PreviousFields: { OutstandingAmount: '5000095' } }),
    );
    change(e);
    return () => x.verifyBurn(r, e, locked);
  };
  validate(burn && x.burn({ account: bob, sender: alice, sequence: 12, preimage: secret }));
  assert.deepEqual(burn()(), {
    receipt: { transactionReference: `0x${'ab'.repeat(32)}`, index: 0, blockNumber: 100, blockHash: `0x${'cd'.repeat(32)}` }, supplyAfterBurn: 95n,
  });
  const nodes = (e) => e.meta.AffectedNodes;
  for (const change of [
    (e) => { e.tx_json.Owner = bob; }, (e) => { e.tx_json.OfferSequence = 13; }, (e) => { e.tx_json.TransactionType = 'EscrowCancel'; },
    (e) => { nodes(e)[0].DeletedNode.FinalFields.Amount.value = '1'; }, (e) => { nodes(e).pop(); }, (e) => { nodes(e).shift(); },
    (e) => { nodes(e)[1].ModifiedNode.PreviousFields.OutstandingAmount = '5000094'; }, (e) => { delete nodes(e)[1].ModifiedNode.PreviousFields; },
  ]) assert.throws(burn(change));
  assert.throws(() => x.verifyRefund(r, entry(x.burn({ account: bob, sender: alice, sequence: 12, preimage: secret })), locked));
});

const incoming = {
  sourceChainId: 1n, sourceBridge: remote.bridge, sourceToken: remote.token, destinationChainId: r.chainId, destinationBridge: r.party,
  destinationToken: r.party, nonce: 1n, depositor: evm('aa'), recipient: x.partyOf(bob, 7), amount: 100n, minimumRecipientAmount: 100n,
  hashlock: p.hashlockOf(secret), refundAfter: 1_800_000_000n, burnBefore: 1_800_003_600n,
};

test('registers only transfers for this route', () => {
  validate(x.register(r, incoming));
  for (const change of [{ sourceChainId: 2n }, { sourceBridge: evm('01') }, { sourceToken: evm('01') }, { destinationChainId: 1n },
    { destinationBridge: evm('01') }, { destinationToken: evm('01') }, { recipient: `0x${'11'.repeat(32)}` }, { recipient: r.party },
    { depositor: `0x${'11'.repeat(32)}` }, { amount: 0n }, { amount: p.MAX_SUPPLY + 1n }, { minimumRecipientAmount: 101n },
    { hashlock: `0x${'0'.repeat(64)}` }, { refundAfter: 0n }, { burnBefore: 1_800_000_000n }]) {
    assert.throws(() => x.register(r, { ...incoming, ...change }), undefined, Object.keys(change)[0]);
  }
  const good = () => entry(x.register(r, incoming), node('CreatedNode', 'Ticket', { NewFields: { TicketSequence: 42 } }));
  assert.equal(x.verifyRegistration(r, good(), incoming).ticket, 42);
  assert.throws(() => x.verifyRegistration(r, good(), { ...incoming, nonce: 2n }), /Another transfer/);
  assert.throws(() => x.verifyRegistration(r, { ...good(), tx_json: { ...good().tx_json, Account: bob } }, incoming));
  assert.throws(() => x.verifyRegistration(r, { ...good(), tx_json: { ...good().tx_json, TicketCount: 2 } }, incoming));
});

test('validators sign only the exact mint', () => {
  const expected = {
    transfer: incoming, ticket: 42, supplyAfterBurn: 5n,
    burnReceipt: { transactionReference: `0x${'ab'.repeat(32)}`, index: 3, blockNumber: 9, blockHash: `0x${'cd'.repeat(32)}` },
  };
  const good = { ...x.mint(r, expected), Fee: '340', SigningPubKey: '', LastLedgerSequence: 9 };
  validate(good);
  x.verifyMint(r, good, expected);
  for (const change of [{ Destination: alice }, { DestinationTag: 8 }, { DestinationTag: undefined }, { Amount: x.xfn(issuanceId, 101) },
    { TicketSequence: 43 }, { Sequence: 5 }, { Flags: 0x00020000 }, { SendMax: '1' }, { DeliverMax: x.xfn(issuanceId, 101) }, { DeliverMin: '1' },
    { Account: bob }, { TransactionType: 'EscrowFinish' }, { Fee: '1000001' }, { Memos: [] }, { Delegate: bob }]) {
    assert.throws(() => x.verifyMint(r, { ...good, ...change }, expected), undefined, JSON.stringify(change));
  }
  const untagged = x.mint(r, { ...expected, transfer: { ...incoming, recipient: x.partyOf(bob) } });
  assert.ok(!('DestinationTag' in untagged));
});

test('the deployment refuses unclear input', () => {
  const list = (n) => Array.from({ length: n }, account).join(',');
  const good = ['testnet', '--admin', alice, '--validators-a', list(3), '--quorum-a', '2', '--validators-b', list(3), '--quorum-b', '2', '--key-file', '/tmp/x'];
  assert.equal(readOptions(good).genesisUnits, 10_000_000_000_000n);
  const without = (name) => good.filter((v, i) => v !== name && good[i - 1] !== name);
  for (const argv of [[], ['toString'], without('--admin'), without('--key-file'), without('--quorum-a'), without('--validators-b'),
    [...good, '--genesis', '2000000001'], [...good, '--quorum-b', '4'], [...good, '--admin', 'r123'], [...good, '--seed', 's']]) {
    assert.throws(() => readOptions(argv), undefined, argv.join(' '));
  }
  assert.ok(!fs.existsSync('/tmp/x'), 'reading options makes no key');
});
