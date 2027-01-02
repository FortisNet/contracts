import assert from 'node:assert/strict';
import test from 'node:test';
import { Wallet, convertStringToHex, validate } from 'xrpl';
import * as p from '../../protocol/protocol.mjs';
import * as x from '../src/xfn.mjs';

const account = () => Wallet.generate().classicAddress;
const [issuer, alice, bob] = [account(), account(), account()];
const evm = (byte) => p.evmParty(`0x${byte.repeat(20)}`);
const remote = { chainId: 1, chainType: p.EVM, bridge: evm('b1'), token: evm('70') };
const r = x.route({ chainId: p.CHAIN_IDS.xrpl.mainnet, issuer, since: 50, remote });
const secret = `0x${'5e'.repeat(32)}`;
const outgoing = {
  sender: alice, sequence: 12, recipient: evm('aa'), amount: 5_000_000n, hashlock: p.hashlockOf(secret), refundAfter: 1_800_000_000, burnBefore: 1_800_003_600,
};
const HASH = { hash: 'AB'.repeat(32), ledger_hash: 'CD'.repeat(32), ledger_index: 100, validated: true };
const node = (kind, LedgerEntryType, fields) => ({ [kind]: { LedgerEntryType, ...fields } });
const entry = (tx, ...nodes) => ({ ...HASH, tx_json: tx, meta: { TransactionResult: 'tesSUCCESS', AffectedNodes: nodes } });
const lockEntry = () => {
  const tx = structuredClone(x.lock(r, outgoing).transaction);
  return entry(tx, node('CreatedNode', 'Escrow', { NewFields: { Amount: structuredClone(tx.Amount) } }));
};

test('amounts are whole units of 0.000001 XFN, however the ledger writes them', () => {
  for (const [units, value] of [[0n, '0'], [1n, '0.000001'], [1_500_000n, '1.5'], [10n ** 13n, '10000000'], [p.MAX_SUPPLY, '2000000000'],
    [p.MAX_SUPPLY - 1n, '1999999999.999999']]) {
    assert.equal(x.valueOf(units), value);
    assert.equal(x.unitsOf(value), units);
  }
  assert.equal(x.unitsOf('1e-6'), 1n);
  assert.equal(x.unitsOf('25E2'), 2_500_000_000n);
  assert.equal(x.unitsOf('1.50'), 1_500_000n);
  for (const bad of ['0.0000001', '1e-7', '-1', '', 'abc', '1.', '.5', '1e400', '0x10', ' 1']) assert.throws(() => x.unitsOf(bad), undefined, bad);
  assert.throws(() => x.valueOf(-1n));
  assert.equal(x.unitsRoundedUp('0.0000001'), 1n);
  assert.equal(x.unitsRoundedUp('1.0000010000000001'), 1_000_002n);
  assert.equal(x.unitsRoundedUp('3'), 3_000_000n);
  assert.equal(x.unitsRoundedUp('-0.0000005'), 0n);
  assert.equal(x.unitsRoundedUp('0'), 0n);
  assert.deepEqual(x.xfn(issuer, 2_500_000n), { currency: 'XFN', issuer, value: '2.5' });
});

test('the supply is what holders have and what is in escrow, rounded up', () => {
  assert.equal(x.supplyOf({}), 0n);
  assert.equal(x.supplyOf({ obligations: { XFN: '9999899.5', USD: '7' }, locked: { XFN: '100.5' } }), 10_000_000_000_000n);
  assert.equal(x.supplyOf({ obligations: { XFN: '1.0000004' }, locked: { XFN: '0.0000004' } }), 1_000_001n);
  assert.equal(x.supplyOf({ obligations: { USD: '7' } }), 0n);
});

test('names accounts like ChainTypes, with and without a tag', () => {
  assert.deepEqual(x.accountOf(x.partyOf(bob, 7)), { address: bob, tag: 7 });
  assert.deepEqual(x.accountOf(x.partyOf(bob, 0)), { address: bob, tag: 0 });
  assert.deepEqual(x.accountOf(x.partyOf(bob)), { address: bob });
  assert.throws(() => x.partyOf('rNope'));
  assert.throws(() => x.accountOf(`0x${'0'.repeat(64)}`));
  assert.throws(() => x.route({ chainId: 5, issuer: 'rNope', since: 1, remote }), /Not an XRP Ledger address/);
  assert.throws(() => x.route({ chainId: 5, issuer, remote }), /ledger the issuer was made in/);
  assert.throws(() => x.route({ chainId: 5, issuer, since: 0, remote }));
  assert.throws(() => x.route({ chainId: 1, issuer, since: 1, remote }), /two chains/);
  assert.throws(() => x.route({ chainId: 5, issuer, since: 1, remote: { ...remote, bridge: '0x01' } }), /Bad remote party/);
  assert.throws(() => x.route({ chainId: 5, issuer, since: 1, remote: { ...remote, token: '0x01' } }), /Bad remote party/);
});

test('the issuer gives up its power over holders', () => {
  const settings = x.issuerSettings(issuer);
  for (const tx of settings) validate(tx);
  assert.equal(Buffer.from(settings[0].Domain, 'hex').toString(), 'token.fortisnet.io');
  // Trading between holders, escrow, and no freeze; never approval of holders (2), a global freeze (7) or clawback (16).
  assert.deepEqual(settings.slice(1).map((tx) => tx.SetFlag), [8, 17, 6]);
  assert.ok(settings.every((tx) => tx.TransferRate === undefined && tx.ClearFlag === undefined));
  validate(x.trustLine(alice, issuer));
  assert.equal(x.trustLine(alice, issuer).LimitAmount.value, '2000000000');
  assert.equal(x.trustLine(alice, issuer, 5n).LimitAmount.value, '0.000005');
  validate(x.disableMasterKey(issuer));
});

test('an issuer with any other setting is at fault', () => {
  const good = () => ({
    account_data: { Domain: convertStringToHex('token.fortisnet.io').toUpperCase() },
    account_flags: {
      defaultRipple: true, allowTrustLineLocking: true, noFreeze: true, allowTrustLineClawback: false, requireAuthorization: false,
      globalFreeze: false, depositAuth: false, requireDestinationTag: false,
    },
  });
  assert.deepEqual(x.issuerFaults(good()), []);
  const lower = good();
  lower.account_data.Domain = lower.account_data.Domain.toLowerCase();
  lower.account_data.TransferRate = 1_000_000_000;
  assert.deepEqual(x.issuerFaults(lower), []);
  assert.deepEqual(x.issuerFaults({ ...good(), account_data: { ...good().account_data, TransferRate: 0 } }), []);
  const changes = {
    'its domain is not token.fortisnet.io': (i) => { i.account_data.Domain = convertStringToHex('fortisnet.io'); },
    'holders cannot send XFN to each other': (i) => { i.account_flags.defaultRipple = false; },
    'XFN cannot be put in escrow': (i) => { i.account_flags.allowTrustLineLocking = false; },
    'it can freeze a holder': (i) => { i.account_flags.noFreeze = false; },
    'it can take XFN back': (i) => { i.account_flags.allowTrustLineClawback = true; },
    'holders need its approval': (i) => { i.account_flags.requireAuthorization = true; },
    'XFN is frozen': (i) => { i.account_flags.globalFreeze = true; },
    'XFN sent to it to be destroyed would be refused': (i) => { i.account_flags.depositAuth = true; },
    'XFN sent to it needs a destination tag': (i) => { i.account_flags.requireDestinationTag = true; },
    'it takes a transfer fee': (i) => { i.account_data.TransferRate = 1_010_000_000; },
    'it has a second key': (i) => { i.account_data.RegularKey = bob; },
  };
  for (const [fault, change] of Object.entries(changes)) {
    const info = good();
    change(info);
    assert.deepEqual(x.issuerFaults(info), [fault]);
  }
  const none = good();
  delete none.account_data.Domain;
  assert.deepEqual(x.issuerFaults(none), ['its domain is not token.fortisnet.io']);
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
  const list = x.signerList(issuer, { groupA: a, quorumA: 2, groupB: b, quorumB: 2 });
  validate(list);
  assert.equal(list.SignerQuorum, 5);
  for (const bad of [{ groupA: a, groupB: [a[0]] }, { groupA: a, groupB: [issuer] }, { groupA: a, groupB: group(30) }, { groupA: a, groupB: ['rNope'] },
    { groupA: a, groupB: b, quorumA: 4 }, { groupA: a, groupB: b, quorumA: 0 }, { groupA: a, groupB: b, quorumA: Number.NaN },
    { groupA: a, groupB: b, quorumB: 4 }]) {
    assert.throws(() => x.signerList(issuer, { quorumA: 1, quorumB: 1, ...bad }));
  }
});

test('a plain multisig is a quorum of distinct accounts', () => {
  const signers = [account(), account(), account()];
  const list = x.multisig(issuer, { signers, quorum: 2 });
  validate(list);
  assert.equal(list.SignerQuorum, 2);
  assert.deepEqual(list.SignerEntries.map(({ SignerEntry: e }) => e.Account).sort(), [...signers].sort());
  for (const bad of [{ signers: [], quorum: 1 }, { signers, quorum: 4 }, { signers, quorum: 0 }, { signers, quorum: 1.5 },
    { signers: [signers[0], signers[0]], quorum: 1 }, { signers: [issuer], quorum: 1 }, { signers: Array.from({ length: 33 }, account), quorum: 1 }]) {
    assert.throws(() => x.multisig(issuer, bad));
  }
});

test('builds an escrow that is the transfer', () => {
  const { transaction, transfer, id } = x.lock(r, outgoing);
  validate(transaction);
  assert.equal(transaction.Destination, issuer);
  assert.deepEqual(transaction.Amount, { currency: 'XFN', issuer, value: '5' });
  assert.equal(transaction.CancelAfter, 1_800_003_600 - 946_684_800);
  assert.deepEqual(x.verifyLock(r, lockEntry()).transfer, transfer);
  assert.equal(x.verifyLock(r, lockEntry()).id, id);
  assert.notEqual(x.lock(r, { ...outgoing, sequence: 13 }).id, id);
  for (const change of [{ amount: 0 }, { amount: p.MAX_SUPPLY + 1n }, { minimumRecipientAmount: 5_000_001n }, { recipient: remote.bridge },
    { recipient: remote.token }, { recipient: x.partyOf(bob, 7) }, { hashlock: `0x${'0'.repeat(64)}` }, { hashlock: '0x12' },
    { burnBefore: 1_800_000_000 }, { refundAfter: 5 }, { sender: issuer }]) {
    assert.throws(() => x.lock(r, { ...outgoing, ...change }), undefined, Object.keys(change)[0]);
  }
});

test('signers refuse an escrow that is anything else', () => {
  const tampered = {
    'not validated': (e) => { e.validated = false; },
    failed: (e) => { e.meta.TransactionResult = 'tecNO_PERMISSION'; },
    'no result': (e) => { delete e.meta; },
    'another type': (e) => { e.tx_json.TransactionType = 'Payment'; },
    'no hash': (e) => { e.hash = 'AB'; },
    'no ledger hash': (e) => { e.ledger_hash = ''; },
    'no ledger': (e) => { e.ledger_index = 0; },
    'another destination': (e) => { e.tx_json.Destination = bob; },
    'another amount': (e) => { e.tx_json.Amount.value = '4.999999'; },
    'another currency': (e) => { e.tx_json.Amount.currency = 'XFM'; },
    'another issuer': (e) => { e.tx_json.Amount.issuer = bob; },
    XRP: (e) => { e.tx_json.Amount = '5000000'; },
    'another kind of token': (e) => { e.tx_json.Amount = { mpt_issuance_id: '00'.repeat(24), value: '5000000' }; },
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
    'two escrows': (e) => { e.meta.AffectedNodes.push(e.meta.AffectedNodes[0]); },
    'less in escrow than was sent': (e) => { e.meta.AffectedNodes[0].CreatedNode.NewFields.Amount.value = '4.9'; },
  };
  for (const [name, change] of Object.entries(tampered)) {
    const e = lockEntry();
    change(e);
    assert.throws(() => x.verifyLock(r, e), undefined, name);
  }
  const elsewhere = x.route({ chainId: p.CHAIN_IDS.xrpl.testnet, issuer, since: 50, remote });
  assert.throws(() => x.verifyLock(elsewhere, lockEntry()), /Not from this ledger/);
  assert.throws(() => x.verifyLock(x.route({ chainId: r.chainId, issuer, since: 50, remote: { ...remote, chainId: 2 } }), lockEntry()), /Not for the paired chain/);
  // A ticket stands in for the sequence number.
  const withTicket = x.lock(r, { ...outgoing, sequence: 77 }).transaction;
  const ticketed = entry({ ...withTicket, Sequence: 0, TicketSequence: 77 }, node('CreatedNode', 'Escrow', { NewFields: { Amount: withTicket.Amount } }));
  assert.equal(x.verifyLock(r, ticketed).sequence, 77);
});

test('evidence of a burn needs the right escrow and the supply of that ledger', () => {
  const locked = x.verifyLock(r, lockEntry());
  const balances = () => ({ account: issuer, ledger_index: 100, ledger_hash: 'cd'.repeat(32), obligations: { XFN: '90' }, locked: { XFN: '5' } });
  const burn = (change = () => {}, balanced = balances()) => {
    const e = entry(
      x.burn({ account: bob, sender: alice, sequence: 12, preimage: secret }),
      node('DeletedNode', 'Escrow', { FinalFields: { Amount: x.xfn(issuer, 5_000_000), Destination: issuer } }),
    );
    change(e);
    return () => x.verifyBurn(r, e, locked, balanced);
  };
  validate(x.burn({ account: bob, sender: alice, sequence: 12, preimage: secret }));
  assert.throws(() => x.burn({ account: bob, sender: alice, sequence: 12, preimage: '0x12' }), /32 bytes/);
  assert.deepEqual(burn()(), {
    receipt: { transactionReference: `0x${'ab'.repeat(32)}`, index: 0, blockNumber: 100, blockHash: `0x${'cd'.repeat(32)}` }, supplyAfterBurn: 95_000_000n,
  });
  const nodes = (e) => e.meta.AffectedNodes;
  for (const change of [
    (e) => { e.tx_json.Owner = bob; }, (e) => { e.tx_json.OfferSequence = 13; }, (e) => { e.tx_json.TransactionType = 'EscrowCancel'; },
    (e) => { nodes(e)[0].DeletedNode.FinalFields.Amount.value = '1'; }, (e) => { nodes(e).pop(); }, (e) => { nodes(e).push(nodes(e)[0]); },
    (e) => { nodes(e)[0].DeletedNode.FinalFields.Destination = bob; },
  ]) assert.throws(burn(change));
  for (const wrong of [null, { ...balances(), account: bob }, { ...balances(), ledger_index: 101 }, { ...balances(), ledger_hash: 'ee'.repeat(32) }]) {
    assert.throws(burn(() => {}, wrong), /not the issuer's in the ledger of the burn/);
  }
  const cancel = () => entry(x.refund({ account: bob, sender: alice, sequence: 12 }),
    node('DeletedNode', 'Escrow', { FinalFields: { Amount: x.xfn(issuer, 5_000_000), Destination: issuer } }));
  validate(cancel().tx_json);
  assert.deepEqual(x.verifyRefund(r, cancel(), locked), { transactionReference: `0x${'ab'.repeat(32)}`, index: 0, blockNumber: 100, blockHash: `0x${'cd'.repeat(32)}` });
  assert.throws(() => x.verifyRefund(r, entry(x.burn({ account: bob, sender: alice, sequence: 12, preimage: secret })), locked));
  assert.throws(() => x.verifyRefund(r, entry(x.refund({ account: bob, sender: alice, sequence: 12 })), locked), /Another escrow/);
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
  assert.throws(() => x.verifyRegistration(r, entry(x.register(r, incoming)), incoming), /No ticket/);
  const two = good();
  two.meta.AffectedNodes.push(two.meta.AffectedNodes[0]);
  assert.throws(() => x.verifyRegistration(r, two, incoming), /No ticket/);
  validate(x.cancelRegistration(r, 42));
  assert.equal(x.cancelRegistration(r, 42).TicketSequence, 42);
});

test('signers sign only the exact mint', () => {
  const expected = {
    transfer: incoming, ticket: 42, supplyAfterBurn: 5n,
    burnReceipt: { transactionReference: `0x${'ab'.repeat(32)}`, index: 3, blockNumber: 9, blockHash: `0x${'cd'.repeat(32)}` },
  };
  const good = { ...x.mint(r, expected), Fee: '340', SigningPubKey: '', LastLedgerSequence: 9 };
  validate(good);
  x.verifyMint(r, good, expected);
  x.verifyMint(r, x.mint(r, expected), expected);
  assert.deepEqual(good.Amount, { currency: 'XFN', issuer, value: '0.0001' });
  for (const change of [{ Destination: alice }, { DestinationTag: 8 }, { DestinationTag: undefined }, { Amount: x.xfn(issuer, 101) },
    { Amount: { ...good.Amount, issuer: bob } }, { Amount: '100' },
    { TicketSequence: 43 }, { Sequence: 5 }, { Flags: 0x00020000 }, { SendMax: '1' }, { DeliverMax: x.xfn(issuer, 101) }, { DeliverMin: '1' },
    { Account: bob }, { TransactionType: 'EscrowFinish' }, { Fee: '1000001' }, { Memos: [] }, { Delegate: bob }, { Paths: [[{ account: bob }]] }]) {
    assert.throws(() => x.verifyMint(r, { ...good, ...change }, expected), undefined, JSON.stringify(change));
  }
  const untagged = x.mint(r, { ...expected, transfer: { ...incoming, recipient: x.partyOf(bob) } });
  assert.ok(!('DestinationTag' in untagged));
});

// ---------------------------------------------------------------- reading the ledger, from a server that answers as told

const missing = () => Object.assign(new Error('not found'), { data: { error: 'actNotFound' } });
/** A client whose answers are looked up by command. A function is called with the request; an Error is thrown. */
const client = (answers, seen = []) => ({
  seen,
  async request(request) {
    seen.push(request);
    let answer = answers[request.command];
    if (typeof answer === 'function') answer = answer(request);
    if (answer instanceof Error) throw answer;
    return { result: answer };
  },
});
const ledger = (changes = {}) => ({
  account_info: { account_flags: { requireDestinationTag: false, depositAuth: false } },
  account_lines: { lines: [{ currency: 'USD', balance: '0', limit: '1' }, { currency: 'XFN', balance: '10.0000001', limit: '20' }] },
  gateway_balances: { validated: true, obligations: { XFN: '1000' } },
  ...changes,
});

test('reads the supply from a validated ledger only', async () => {
  const c = client(ledger({ gateway_balances: { validated: true, obligations: { XFN: '7' }, locked: { XFN: '1' } } }));
  assert.equal((await x.supply(c, r)).units, 8_000_000n);
  assert.deepEqual(c.seen[0], { command: 'gateway_balances', account: issuer, ledger_index: 'validated' });
  await x.supply(c, r, 99);
  assert.equal(c.seen[1].ledger_index, 99);
  await assert.rejects(x.supply(client(ledger({ gateway_balances: { validated: false } })), r), /Not a validated ledger/);
});

test('says why a transfer could not be paid out', async () => {
  const transfer = (amount, recipient = x.partyOf(bob)) => ({ ...incoming, recipient, amount });
  const why = (changes, amount = 9_000_000n, recipient) => x.undeliverable(client(ledger(changes)), r, transfer(amount, recipient));
  assert.equal(await why({}), null);
  // 10.0000001 held counts as 10.000001, so 9.999999 more fits a limit of 20 and 10 more does not.
  assert.equal(await why({}, 9_999_999n), null);
  assert.equal(await why({}, 10_000_000n), 'the account\'s trust line has no room');
  assert.equal(await why({ account_info: missing() }), 'the account does not exist');
  assert.equal(await why({ account_info: { account_flags: { requireDestinationTag: true } } }), 'the account requires a destination tag');
  assert.equal(await why({ account_info: { account_flags: { requireDestinationTag: true } } }, 1n, x.partyOf(bob, 7)), null);
  assert.equal(await why({ account_info: { account_flags: { depositAuth: true } } }), 'the account accepts only payments it approved');
  assert.equal(await why({ account_info: { account_flags: {}, pseudo_account: { type: 'AMM' } } }), 'the account belongs to the ledger itself');
  assert.equal(await why({ account_lines: { lines: [{ currency: 'USD', balance: '0', limit: '1' }] } }), 'the account has no trust line for XFN');
  assert.equal(await why({ gateway_balances: { validated: true, obligations: { XFN: '1999999991' } } }), null);
  assert.equal(await why({ gateway_balances: { validated: true, obligations: { XFN: '1999999991.000001' } } }), 'the supply cap leaves no room');
  assert.equal(await why({ gateway_balances: { validated: true, obligations: { XFN: '1999999000' }, locked: { XFN: '999' } } }), 'the supply cap leaves no room');
  await assert.rejects(why({ account_info: new Error('the server is down') }), /server is down/);
  const c = client(ledger());
  await x.undeliverable(c, r, transfer(1n));
  assert.deepEqual(c.seen[1], { ledger_index: 'validated', command: 'account_lines', account: bob, peer: issuer });
});

test('finds a registration only in the issuer\'s whole history', async () => {
  const id = p.transferId(incoming);
  const tx = (transaction, result = 'tesSUCCESS') => ({ tx_json: transaction, meta: { TransactionResult: result } });
  const registration = x.register(r, incoming);
  const history = (pages, complete = '32-1000') => client({
    server_info: { info: { complete_ledgers: complete, validated_ledger: { seq: 1000 } } },
    account_tx: ({ marker }) => ({ validated: true, transactions: pages[marker ?? 0], marker: (marker ?? 0) + 1 < pages.length ? (marker ?? 0) + 1 : undefined }),
  });
  const noise = [
    tx({ TransactionType: 'Payment', Account: issuer }), tx({ TransactionType: 'TicketCreate', Account: bob, Memos: registration.Memos }),
    tx(registration, 'tecINSUFFICIENT_RESERVE'), tx({ TransactionType: 'TicketCreate', Account: issuer, TicketCount: 1 }),
    tx(x.register(r, { ...incoming, nonce: 2n })),
  ];
  assert.equal(await x.wasRegistered(history([noise]), r, id), false);
  assert.equal(await x.wasRegistered(history([noise, [], [tx(registration)]]), r, id), true);
  assert.equal(await x.wasRegistered(history([[]], '1-10, 40-2000'), r, id), false);
  const c = history([[]]);
  await x.wasRegistered(c, r, id);
  assert.deepEqual(c.seen[1], { command: 'account_tx', account: issuer, ledger_index_min: 50, ledger_index_max: 1000, limit: 200, marker: undefined });
  for (const complete of ['51-1000', '1-999', '1-40,60-1000', 'empty', '', '1000']) {
    await assert.rejects(x.wasRegistered(history([[tx(registration)]], complete), r, id), /whole history/, complete);
  }
  assert.equal(await x.wasRegistered(history([[tx(registration)]], '1000'), { ...r, since: 1000 }, id), true);
  await assert.rejects(x.wasRegistered(history([[]]), { ...r, since: 1001 }, id), /whole history/);
  const unvalidated = client({ server_info: { info: { complete_ledgers: '1-1000', validated_ledger: { seq: 1000 } } }, account_tx: { validated: false, transactions: [] } });
  await assert.rejects(x.wasRegistered(unvalidated, r, id), /Not validated history/);
  await assert.rejects(x.wasRegistered(client({ server_info: { info: { complete_ledgers: 'empty' } } }), r, id), /whole history/);
});
