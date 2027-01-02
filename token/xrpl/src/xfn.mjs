// XFN on the XRP Ledger: every transaction that issues, burns or mints it, and the checks signers run on them.
//
// The XRP Ledger's main network runs no smart contracts, so the rules of `FortisNetToken` and `InterledgerBridge`
// are divided between the ledger and whoever signs for the issuing account:
//
// - XFN is an issued token, the ledger's classic kind: a currency code and the account that issues it. Holders keep
//   it on a trust line to that account. It trades on the ledger's exchange and in its liquidity pools.
// - The ledger enforces that nobody can freeze one holder's XFN or take XFN back: the issuing account gave both up
//   for good. The ledger does not cap the supply of an issued token. The 2 billion cap is a rule of the signers,
//   which `undeliverable` checks and anyone can watch.
// - Leaving the ledger, a transfer is an escrow of XFN to the issuer, locked with the same SHA-256 hashlock as on
//   EVM chains. Finishing it delivers the XFN to its issuer, which destroys it. If it is not finished in time, only
//   the sender can get it. The issuer signs neither.
// - Arriving on the ledger, each transfer is registered by creating a ticket, and is minted with that ticket.
//   The ledger lets a ticket be used once, so a registration can never be minted twice.
//
// The functions named `verify...` take what a signer reads from its own server, in a validated ledger, and throw
// unless every detail is right. A signer must run them itself and never sign on somebody else's word.
import { AccountSetAsfFlags, convertStringToHex, decodeAccountID, encodeAccountID, isValidClassicAddress } from 'xrpl';
import * as p from '../../protocol/protocol.mjs';

export const CURRENCY = 'XFN';
export const DECIMALS = 6;
/** Where the issuing account says its description is: https://token.fortisnet.io/.well-known/xrp-ledger.toml */
export const DOMAIN = 'token.fortisnet.io';

const RIPPLE_EPOCH = 946_684_800;
/** Finishing with a hashlock costs 330 drops plus 10 for every 16 bytes of the 36-byte fulfillment. */
const FINISH_FEE_DROPS = 330 + 10 * 3;
const MAX_SIGNERS = 32;
/** Far more than 32 signatures cost, far less than the issuer holds. */
const MAX_FEE_DROPS = 1_000_000n;
const MEMO_TRANSFER = 'fortisnet.io/bridge-transfer-v1';
const MEMO_MINT = 'fortisnet.io/bridge-mint-v1';

const need = (condition, message) => { if (!condition) throw new Error(message); };
const hex = (bytes) => Buffer.from(bytes).toString('hex');
const word = (text) => `0x${text.toLowerCase()}`;
const same = (a, b) => String(a).toLowerCase() === String(b).toLowerCase();
const memo = (type, data) => ({ Memo: { MemoType: convertStringToHex(type), MemoData: data.replace(/^0x/, '').toUpperCase() } });
const memosOf = (tx, type) => (tx.Memos ?? []).filter(({ Memo }) => Memo.MemoType === convertStringToHex(type));
const hasMemo = (tx, type) => memosOf(tx, type).length > 0;
const readMemo = (tx, type) => {
  const found = memosOf(tx, type);
  need(found.length === 1, `Expected one ${type} memo`);
  return word(found[0].Memo.MemoData);
};

// ---------------------------------------------------------------- amounts

// The ledger keeps an issued token as a decimal number with 16 significant digits, not as a count of units. XFN
// has six decimals everywhere, so here one unit is 0.000001 XFN, and every amount up to the cap is exact. Trading
// can leave a holder with a remainder smaller than a unit; the bridge never moves one.
const FINE = 90;
const PER_UNIT = 10n ** BigInt(FINE - DECIMALS);

/** A ledger amount, which may be written like 1.5 or 1e-7, as a whole number of 10^-90. */
function fine(value) {
  const found = /^(-?)(\d+)(?:\.(\d+))?(?:e([+-]?\d+))?$/i.exec(String(value));
  need(found, 'Not an amount');
  const [, sign, whole, fraction = '', exponent = '0'] = found;
  const shift = FINE + Number(exponent) - fraction.length;
  need(shift >= 0 && shift <= 300, 'Amount out of range');
  return (sign ? -1n : 1n) * BigInt(whole + fraction) * 10n ** BigInt(shift);
}

/** Units as the ledger writes them: 1500000 is "1.5". */
export function valueOf(units) {
  const n = BigInt(units);
  need(n >= 0n, 'Not an amount');
  const fraction = String(n % 10n ** BigInt(DECIMALS)).padStart(DECIMALS, '0').replace(/0+$/, '');
  return `${n / 10n ** BigInt(DECIMALS)}${fraction ? `.${fraction}` : ''}`;
}

/** A ledger amount in units. Refuses one that is negative or not a whole number of units. */
export function unitsOf(value) {
  const n = fine(value);
  need(n >= 0n && n % PER_UNIT === 0n, 'Not a whole number of XFN units');
  return n / PER_UNIT;
}

const unitsUp = (n) => (n <= 0n ? n / PER_UNIT : (n + PER_UNIT - 1n) / PER_UNIT);
/** A ledger amount in units, rounded up. For balances, which trading can leave between two units. */
export const unitsRoundedUp = (value) => unitsUp(fine(value));

export const xfn = (issuer, units) => ({ currency: CURRENCY, issuer, value: valueOf(units) });
const isXfn = (r, amount, units) => amount?.currency === CURRENCY && amount.issuer === r.issuer
  && fine(amount.value) === BigInt(units) * PER_UNIT;

// ---------------------------------------------------------------- parties

export function partyOf(address, tag) {
  need(isValidClassicAddress(address), 'Not an XRP Ledger address');
  return p.taggedParty(word(hex(decodeAccountID(address))), tag);
}

export function accountOf(party) {
  need(p.isValidParty(party, p.TAGGED20), 'Not a TAGGED20 party');
  const address = encodeAccountID(Buffer.from(party.slice(26), 'hex'));
  return party.startsWith('0x01') ? { address, tag: Number.parseInt(party.slice(4, 12), 16) } : { address };
}

/**
 * One route: `chainId` of this ledger, the issuing account, and the bridge at the other end. The issuer both issues
 * the token and operates the bridge, so it is both parties of this side. `since` is the ledger in which the issuing
 * account was made: its history from there on is what `wasRegistered` reads.
 */
export function route({ chainId, issuer, since, remote }) {
  need(isValidClassicAddress(issuer), 'Not an XRP Ledger address');
  need(Number.isInteger(since) && since > 0, 'A route needs the ledger the issuer was made in');
  need(p.isValidParty(remote.bridge, remote.chainType) && p.isValidParty(remote.token, remote.chainType), 'Bad remote party');
  need(BigInt(remote.chainId) !== BigInt(chainId), 'A route needs two chains');
  return { chainId: BigInt(chainId), issuer, since, party: partyOf(issuer), remote: { ...remote, chainId: BigInt(remote.chainId) } };
}

// ---------------------------------------------------------------- issuing

/**
 * What makes an account the issuer of XFN, one transaction each, in this order. The last is permanent: with it the
 * issuer can never freeze a single holder, and can never turn on taking XFN back.
 */
export function issuerSettings(issuer) {
  const f = AccountSetAsfFlags;
  const set = (SetFlag) => ({ TransactionType: 'AccountSet', Account: issuer, SetFlag });
  return [
    { TransactionType: 'AccountSet', Account: issuer, Domain: convertStringToHex(DOMAIN).toUpperCase() },
    // Lets holders send XFN to each other and trade it, which a new account's trust lines would refuse.
    set(f.asfDefaultRipple),
    // Lets XFN be put in escrow, which is how it leaves the ledger.
    set(f.asfAllowTrustLineLocking),
    set(f.asfNoFreeze),
  ];
}

/**
 * Why an account is not a sound issuer of XFN, as a list; empty if it is. `info` is the result of `account_info`.
 * A transfer fee, approval of holders and the taking back of XFN must all be off, and the three settings on.
 */
export function issuerFaults(info) {
  const { account_data: data, account_flags: flags } = info;
  const faults = [];
  const fault = (wrong, text) => { if (wrong) faults.push(text); };
  fault(!same(data.Domain ?? '', convertStringToHex(DOMAIN)), `its domain is not ${DOMAIN}`);
  fault(!flags.defaultRipple, 'holders cannot send XFN to each other');
  fault(!flags.allowTrustLineLocking, 'XFN cannot be put in escrow');
  fault(!flags.noFreeze, 'it can freeze a holder');
  fault(flags.allowTrustLineClawback, 'it can take XFN back');
  fault(flags.requireAuthorization, 'holders need its approval');
  fault(flags.globalFreeze, 'XFN is frozen');
  fault(flags.depositAuth, 'XFN sent to it to be destroyed would be refused');
  fault(flags.requireDestinationTag, 'XFN sent to it needs a destination tag');
  fault(data.TransferRate !== undefined && data.TransferRate !== 0 && data.TransferRate !== 1_000_000_000, 'it takes a transfer fee');
  fault(data.RegularKey !== undefined, 'it has a second key');
  return faults;
}

/** A holder's trust line: without one an account cannot receive XFN. `limit` is the most it is willing to hold. */
export const trustLine = (account, issuer, limit = p.MAX_SUPPLY) =>
  ({ TransactionType: 'TrustSet', Account: account, LimitAmount: xfn(issuer, limit) });

function signerEntries(issuer, signers, quorum) {
  need(signers.every(isValidClassicAddress) && new Set([...signers, issuer]).size === signers.length + 1, 'Signers must be distinct accounts');
  need(signers.length > 0 && signers.length <= MAX_SIGNERS, `From 1 to ${MAX_SIGNERS} signers`);
  need(Number.isInteger(quorum) && quorum > 0 && quorum <= signers.length, 'Bad quorum');
  return {
    TransactionType: 'SignerListSet', Account: issuer, SignerQuorum: quorum,
    SignerEntries: [...signers].sort((a, b) => Buffer.compare(decodeAccountID(a), decodeAccountID(b)))
      .map((Account) => ({ SignerEntry: { Account, SignerWeight: 1 } })),
  };
}

/** A plain multisig for the issuer: `quorum` of `signers`. */
export const multisig = (issuer, { signers, quorum }) => signerEntries(issuer, signers, quorum);

/**
 * The issuer's signer list for two validator groups. The ledger counts one total and knows no groups, so the quorum
 * is set high enough that reaching it always takes `quorumA` of group A and `quorumB` of group B, even if every
 * member of the other signs. With two of three required in each, that is five of six.
 */
export function signerList(issuer, { groupA, quorumA, groupB, quorumB }) {
  for (const [quorum, group] of [[quorumA, groupA], [quorumB, groupB]]) {
    need(Number.isInteger(quorum) && quorum > 0 && quorum <= group.length, 'Bad quorum');
  }
  return signerEntries(issuer, [...groupA, ...groupB], Math.max(groupA.length + quorumB, groupB.length + quorumA));
}

export const disableMasterKey = (issuer) =>
  ({ TransactionType: 'AccountSet', Account: issuer, SetFlag: AccountSetAsfFlags.asfDisableMaster });

/**
 * All XFN that exists, in units, from the result of `gateway_balances` for the issuer: what holders have and what
 * is in escrow. Rounded up, so a remainder left by trading never hides a unit.
 */
export function supplyOf(balances) {
  const of = (amounts) => fine(amounts?.[CURRENCY] ?? '0');
  return unitsUp(of(balances.obligations) + of(balances.locked));
}

// ---------------------------------------------------------------- leaving the ledger

/** Unique for every escrow ever made: the sender's account and the sequence or ticket number it used. */
const nonceOf = (address, sequence) => (BigInt(word(hex(decodeAccountID(address)))) << 32n) | BigInt(sequence);

/** Step 1, signed by the sender. `sequence` is the account sequence, or the ticket, that the transaction will use. */
export function lock(r, { sender, sequence, recipient, amount, minimumRecipientAmount = 0n, hashlock, refundAfter, burnBefore }) {
  const transfer = {
    sourceChainId: r.chainId, sourceBridge: r.party, sourceToken: r.party, destinationChainId: r.remote.chainId,
    destinationBridge: r.remote.bridge, destinationToken: r.remote.token, nonce: nonceOf(sender, sequence),
    depositor: partyOf(sender), recipient, amount: BigInt(amount), minimumRecipientAmount: BigInt(minimumRecipientAmount),
    hashlock, refundAfter: BigInt(refundAfter), burnBefore: BigInt(burnBefore),
  };
  checkOutgoing(r, transfer);
  need(sender !== r.issuer, 'The issuer has no XFN to send');
  return {
    transfer,
    id: p.transferId(transfer),
    transaction: {
      TransactionType: 'EscrowCreate', Account: sender, Destination: r.issuer, Sequence: sequence, Amount: xfn(r.issuer, transfer.amount),
      // Crypto-condition PREIMAGE-SHA-256 for a 32-byte secret: its fingerprint is exactly the hashlock.
      Condition: `A0258020${hashlock.slice(2).toUpperCase()}810120`,
      // The ledger refuses to finish after this time and refuses to cancel before it.
      CancelAfter: Number(burnBefore) - RIPPLE_EPOCH, Memos: [memo(MEMO_TRANSFER, p.encodeTransfer(transfer))],
    },
  };
}

function checkOutgoing(r, t) {
  need(t.sourceChainId === r.chainId && same(t.sourceBridge, r.party) && same(t.sourceToken, r.party), 'Not from this ledger');
  need(t.destinationChainId === r.remote.chainId && same(t.destinationBridge, r.remote.bridge)
    && same(t.destinationToken, r.remote.token), 'Not for the paired chain');
  need(p.isValidParty(t.recipient, r.remote.chainType) && !same(t.recipient, r.remote.bridge) && !same(t.recipient, r.remote.token), 'Bad recipient');
  need(t.amount > 0n && t.amount <= p.MAX_SUPPLY && t.minimumRecipientAmount <= t.amount, 'Bad amount');
  need(/^0x[0-9a-f]{64}$/i.test(t.hashlock) && BigInt(t.hashlock) !== 0n, 'Bad hashlock');
  need(t.refundAfter > BigInt(RIPPLE_EPOCH) && t.burnBefore > t.refundAfter, 'Bad deadlines');
}

/** Step 4, by anyone who has the sender's secret: burn. The sender must reveal it only once step 3 is done. */
export function burn({ account, sender, sequence, preimage }) {
  need(/^0x[0-9a-f]{64}$/i.test(preimage), 'The secret must be 32 bytes');
  return {
    TransactionType: 'EscrowFinish', Account: account, Owner: sender, OfferSequence: sequence, Fee: String(FINISH_FEE_DROPS),
    Condition: `A0258020${p.hashlockOf(preimage).slice(2).toUpperCase()}810120`, Fulfillment: `A0228020${preimage.slice(2).toUpperCase()}`,
  };
}

/** After `burnBefore`, by anyone: return an escrow that was not burned to its sender. */
export const refund = ({ account, sender, sequence }) =>
  ({ TransactionType: 'EscrowCancel', Account: account, Owner: sender, OfferSequence: sequence });

// ---------------------------------------------------------------- arriving on the ledger

/** Step 2, signed for the issuer: register a transfer seen locked on the other chain, as one new ticket. */
export function register(r, transfer) {
  const t = p.decodeTransfer(p.encodeTransfer(transfer));
  checkIncoming(r, t);
  return { TransactionType: 'TicketCreate', Account: r.issuer, TicketCount: 1, Memos: [memo(MEMO_TRANSFER, p.encodeTransfer(t))] };
}

function checkIncoming(r, t) {
  need(t.sourceChainId === r.remote.chainId && same(t.sourceBridge, r.remote.bridge) && same(t.sourceToken, r.remote.token), 'Not from the paired chain');
  need(t.destinationChainId === r.chainId && same(t.destinationBridge, r.party) && same(t.destinationToken, r.party), 'Not for this ledger');
  need(p.isValidParty(t.recipient, p.TAGGED20) && accountOf(t.recipient).address !== r.issuer, 'Bad recipient');
  need(p.isValidParty(t.depositor, r.remote.chainType), 'Bad depositor');
  // There is no bridge fee on this ledger, so any minimum up to the amount is met.
  need(t.amount > 0n && t.amount <= p.MAX_SUPPLY && t.minimumRecipientAmount <= t.amount, 'Bad amount');
  need(BigInt(t.hashlock) !== 0n && t.refundAfter > 0n && t.burnBefore > t.refundAfter, 'Bad hashlock or deadlines');
}

/** Step 5, signed for the issuer: mint a transfer seen burned, with the ticket of its registration. */
export function mint(r, { transfer, ticket, burnReceipt, supplyAfterBurn }) {
  const t = p.decodeTransfer(p.encodeTransfer(transfer));
  checkIncoming(r, t);
  const { address, tag } = accountOf(t.recipient);
  return {
    TransactionType: 'Payment', Account: r.issuer, Destination: address, ...(tag === undefined ? {} : { DestinationTag: tag }),
    Amount: xfn(r.issuer, t.amount), Sequence: 0, TicketSequence: ticket,
    Memos: [memo(MEMO_MINT, p.transferId(t) + p.evidenceHash(burnReceipt, supplyAfterBurn).slice(2))],
  };
}

/** Signed for the issuer once the other chain refunded: use up the ticket, so it can never mint. */
export const cancelRegistration = (r, ticket) =>
  ({ TransactionType: 'AccountSet', Account: r.issuer, Sequence: 0, TicketSequence: ticket });

// ---------------------------------------------------------------- what signers verify

/** `entry` is the result of the `tx` command, API version 2. Returns the receipt the other chain gets. */
function finalized(entry, type) {
  need(entry.validated === true && entry.meta?.TransactionResult === 'tesSUCCESS', 'Not final and successful');
  need(entry.tx_json?.TransactionType === type, `Not a ${type}`);
  need(/^[0-9A-F]{64}$/i.test(entry.hash) && /^[0-9A-F]{64}$/i.test(entry.ledger_hash) && entry.ledger_index > 0, 'Incomplete transaction');
  // A transaction here carries exactly one burn, so its index is always zero.
  return { transactionReference: word(entry.hash), index: 0, blockNumber: entry.ledger_index, blockHash: word(entry.ledger_hash) };
}
const nodes = (entry, kind, type) => entry.meta.AffectedNodes.map((n) => n[kind]).filter((n) => n?.LedgerEntryType === type);

/** Step 1: the escrow is exactly the transfer it claims to be. */
export function verifyLock(r, entry) {
  const receipt = finalized(entry, 'EscrowCreate');
  const tx = entry.tx_json;
  const transfer = p.decodeTransfer(readMemo(tx, MEMO_TRANSFER));
  checkOutgoing(r, transfer);
  const sequence = tx.TicketSequence ?? tx.Sequence;
  need(tx.Destination === r.issuer && tx.Account !== r.issuer && tx.FinishAfter === undefined, 'Not an escrow for this bridge');
  need(isXfn(r, tx.Amount, transfer.amount), 'The escrow holds something else');
  need(same(transfer.depositor, partyOf(tx.Account)) && transfer.nonce === nonceOf(tx.Account, sequence), 'Not the sender\'s own transfer');
  need(same(tx.Condition, `A0258020${transfer.hashlock.slice(2)}810120`), 'Another hashlock');
  need(BigInt(tx.CancelAfter) + BigInt(RIPPLE_EPOCH) === transfer.burnBefore, 'Another deadline');
  const [escrow, ...more] = nodes(entry, 'CreatedNode', 'Escrow');
  // What the ledger holds, which a transfer fee would have made less than what was sent.
  need(escrow && !more.length && isXfn(r, escrow.NewFields.Amount, transfer.amount), 'No escrow of that amount was created');
  return { transfer, id: p.transferId(transfer), sender: tx.Account, sequence, receipt };
}

function closedEscrow(r, entry, locked) {
  const [escrow, ...more] = nodes(entry, 'DeletedNode', 'Escrow');
  need(escrow && !more.length && entry.tx_json.Owner === locked.sender && entry.tx_json.OfferSequence === locked.sequence, 'Another escrow');
  need(escrow.FinalFields.Destination === r.issuer && isXfn(r, escrow.FinalFields.Amount, locked.transfer.amount), 'Another amount');
}

/**
 * Step 4: the escrow of `locked`, from `verifyLock`, was burned. Returns the evidence both groups sign.
 *
 * The ledger keeps no running total of an issued token, so the supply comes from `balances`: the result of
 * `gateway_balances` for the issuer, asked for the very ledger the burn is in. It is the supply when that ledger
 * closed.
 */
export function verifyBurn(r, entry, locked, balances) {
  const receipt = finalized(entry, 'EscrowFinish');
  closedEscrow(r, entry, locked);
  need(balances?.account === r.issuer && balances.ledger_index === entry.ledger_index
    && same(balances.ledger_hash, entry.ledger_hash), 'The balances are not the issuer\'s in the ledger of the burn');
  return { receipt, supplyAfterBurn: supplyOf(balances) };
}

/** The escrow of `locked` went back to its sender. */
export function verifyRefund(r, entry, locked) {
  const receipt = finalized(entry, 'EscrowCancel');
  closedEscrow(r, entry, locked);
  return receipt;
}

/** Step 2: `transfer` is registered. Returns the ticket that will mint it, and the receipt for the other chain. */
export function verifyRegistration(r, entry, transfer) {
  const receipt = finalized(entry, 'TicketCreate');
  need(entry.tx_json.Account === r.issuer && entry.tx_json.TicketCount === 1, 'Not a registration');
  need(same(readMemo(entry.tx_json, MEMO_TRANSFER), p.encodeTransfer(transfer)), 'Another transfer');
  const [ticket, ...more] = nodes(entry, 'CreatedNode', 'Ticket');
  need(ticket && !more.length, 'No ticket was created');
  return { ticket: ticket.NewFields.TicketSequence, receipt };
}

/** Before signing a mint: it is, field for field, the one for this registration. */
export function verifyMint(r, transaction, expected) {
  const wanted = mint(r, expected);
  const ignored = new Set(['Fee', 'SigningPubKey', 'Signers', 'TxnSignature', 'LastLedgerSequence', 'Flags']);
  need(BigInt(transaction.Fee ?? 0) <= MAX_FEE_DROPS, 'Fee too high');
  // A partial payment could deliver less than it says.
  need((transaction.Flags ?? 0) === 0, 'Unexpected flags');
  for (const name of new Set([...Object.keys(wanted), ...Object.keys(transaction)])) {
    if (!ignored.has(name)) need(JSON.stringify(transaction[name]) === JSON.stringify(wanted[name]), `Unexpected ${name}`);
  }
}

// ---------------------------------------------------------------- reading the ledger

/** All XFN that exists at a ledger, in units, and the answer it was read from. */
export async function supply(client, r, ledger = 'validated') {
  const { result } = await client.request({ command: 'gateway_balances', account: r.issuer, ledger_index: ledger });
  need(result.validated === true, 'Not a validated ledger');
  return { units: supplyOf(result), balances: result };
}

/**
 * Before registering, and again before signing the mint: why `transfer` could not be paid out right now, or null
 * if it could. An account needs a trust line with room for the XFN, and may insist on a destination tag. Refusing
 * here is what lets the sender be refunded. This is also where the 2 billion cap is kept.
 */
export async function undeliverable(client, r, transfer) {
  const { address, tag } = accountOf(transfer.recipient);
  const ask = async (request) => {
    try { return (await client.request({ ledger_index: 'validated', ...request })).result; } catch (error) {
      if (['actNotFound', 'entryNotFound', 'objectNotFound'].includes(error.data?.error)) return null;
      throw error;
    }
  };
  const account = await ask({ command: 'account_info', account: address });
  if (!account) return 'the account does not exist';
  if (account.account_flags.requireDestinationTag && tag === undefined) return 'the account requires a destination tag';
  if (account.account_flags.depositAuth) return 'the account accepts only payments it approved';
  if (account.pseudo_account) return 'the account belongs to the ledger itself';
  const { lines } = await ask({ command: 'account_lines', account: address, peer: r.issuer });
  const line = lines.find((l) => l.currency === CURRENCY);
  if (!line) return 'the account has no trust line for XFN';
  if (unitsUp(fine(line.balance)) + transfer.amount > unitsOf(line.limit)) return 'the account\'s trust line has no room';
  if ((await supply(client, r)).units + transfer.amount > p.MAX_SUPPLY) return 'the supply cap leaves no room';
  return null;
}

/** Whether the server's own history has every ledger from `first` to `last`. */
function covers(complete, first, last) {
  return String(complete).split(',').some((range) => {
    const [from, to = from] = range.trim().split('-').map(Number);
    return from <= first && to >= last;
  });
}

/**
 * Before registering: whether `id` was ever registered. The ledger would accept a second ticket for the same
 * transfer, so every signer must look. It reads the issuer's history from the ledger the issuer was made in, and
 * refuses a server that does not have all of it, because a missing ledger could hide a registration.
 */
export async function wasRegistered(client, r, id) {
  const { info } = (await client.request({ command: 'server_info' })).result;
  const last = info.validated_ledger?.seq;
  need(last >= r.since && covers(info.complete_ledgers, r.since, last), 'The server does not have the issuer\'s whole history');
  let marker;
  do {
    const { result } = await client.request({
      command: 'account_tx', account: r.issuer, ledger_index_min: r.since, ledger_index_max: last, limit: 200, marker,
    });
    need(result.validated === true, 'Not validated history');
    for (const { tx_json: tx, meta } of result.transactions) {
      if (tx.TransactionType !== 'TicketCreate' || tx.Account !== r.issuer || meta.TransactionResult !== 'tesSUCCESS') continue;
      // A ticket without this memo was made for something else, such as a change of signers.
      if (!hasMemo(tx, MEMO_TRANSFER)) continue;
      if (p.transferId(p.decodeTransfer(readMemo(tx, MEMO_TRANSFER))) === id) return true;
    }
    marker = result.marker;
  } while (marker);
  return false;
}
