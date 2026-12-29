// XFN on the XRP Ledger: every transaction that issues, burns or mints it, and the checks validators run on them.
//
// The XRP Ledger has no smart contracts, so the rules of `FortisNetToken` and `InterledgerBridge` are divided
// between the ledger and the validators:
//
// - XFN is a Multi-Purpose Token (XLS-33). The ledger enforces its 2 billion cap and that nobody can freeze it, take
//   it back or change it.
// - The issuing account has no key of its own. Only its signer list, the two validator groups together, can act.
// - Leaving the ledger, a transfer is an escrow of XFN to the issuer, locked with the same SHA-256 hashlock as on
//   EVM chains. Finishing it returns the XFN to the issuer, which destroys it. If it is not finished in time, only
//   the sender can get it. No validator signature is involved in either.
// - Arriving on the ledger, each transfer is registered by creating a ticket, and is minted with that ticket.
//   The ledger lets a ticket be used once, so a registration can never be minted twice.
//
// The functions named `verify...` take what a validator reads from its own node, in a validated ledger, and throw
// unless every detail is right. A validator must run them itself and never sign on somebody else's word.
import {
  AccountSetAsfFlags, MPTokenIssuanceCreateFlags, convertStringToHex, decodeAccountID, encodeAccountID,
  encodeMPTokenMetadata, isValidClassicAddress, validateMPTokenMetadata,
} from 'xrpl';
import * as p from '../../protocol/protocol.mjs';

const RIPPLE_EPOCH = 946_684_800;
/** Finishing with a hashlock costs 330 drops plus 10 for every 16 bytes of the 36-byte fulfillment. */
const FINISH_FEE_DROPS = 330 + 10 * 3;
const MAX_SIGNERS = 32;
/** Far more than 32 signatures cost, far less than the issuer holds. */
const MAX_FEE_DROPS = 1_000_000n;
const MEMO_TRANSFER = 'fortisnet.io/bridge-transfer-v1';
const MEMO_MINT = 'fortisnet.io/bridge-mint-v1';

/** XLS-89. Permanent, like everything else in the issuance. */
export const METADATA = {
  ticker: 'XFN',
  name: 'FortisNet Token',
  desc: 'The token of FortisNet, issued on several chains and moved between them by burning and minting.',
  icon: 'https://fortisnet.io/assets/logos/fortis-favicon.svg',
  asset_class: 'other',
  issuer_name: 'FortisNet',
  uris: [{ uri: 'https://fortisnet.io', category: 'website', title: 'FortisNet' }],
};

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
 * One route: `chainId` of this ledger, the issuing account, the issuance, and the bridge at the other end.
 * The issuer both issues the token and operates the bridge, so it is both parties of this side.
 */
export function route({ chainId, issuer, issuanceId, remote }) {
  need(/^[0-9A-F]{48}$/i.test(issuanceId) && same(issuanceId.slice(8), hex(decodeAccountID(issuer))), 'The issuance is not this issuer\'s');
  need(p.isValidParty(remote.bridge, remote.chainType) && p.isValidParty(remote.token, remote.chainType), 'Bad remote party');
  need(BigInt(remote.chainId) !== BigInt(chainId), 'A route needs two chains');
  return { chainId: BigInt(chainId), issuer, issuanceId: issuanceId.toUpperCase(), party: partyOf(issuer), remote: { ...remote, chainId: BigInt(remote.chainId) } };
}

// ---------------------------------------------------------------- issuing

/** The token. Without the lock, clawback and authorization flags, those powers never exist for XFN. */
export function issuanceCreate(issuer) {
  need(validateMPTokenMetadata(encodeMPTokenMetadata(METADATA)).length === 0, 'Bad metadata');
  const f = MPTokenIssuanceCreateFlags;
  return {
    TransactionType: 'MPTokenIssuanceCreate', Account: issuer, AssetScale: 6, MaximumAmount: String(p.MAX_SUPPLY),
    Flags: f.tfMPTCanTransfer | f.tfMPTCanTrade | f.tfMPTCanEscrow, MPTokenMetadata: encodeMPTokenMetadata(METADATA),
  };
}

/**
 * The issuer's signer list. The ledger counts one total and knows no groups, so the quorum is set high enough that
 * reaching it always takes `quorumA` of group A and `quorumB` of group B, even if every member of the other signs.
 * With two of three required in each, that is five of six.
 */
export function signerList(issuer, { groupA, quorumA, groupB, quorumB }) {
  const all = [...groupA, ...groupB];
  need(all.every(isValidClassicAddress) && new Set([...all, issuer]).size === all.length + 1, 'Signers must be distinct accounts');
  need(all.length <= MAX_SIGNERS, `At most ${MAX_SIGNERS} signers`);
  for (const [quorum, group] of [[quorumA, groupA], [quorumB, groupB]]) {
    need(Number.isInteger(quorum) && quorum > 0 && quorum <= group.length, 'Bad quorum');
  }
  return {
    TransactionType: 'SignerListSet', Account: issuer, SignerQuorum: Math.max(groupA.length + quorumB, groupB.length + quorumA),
    SignerEntries: [...all].sort((a, b) => Buffer.compare(decodeAccountID(a), decodeAccountID(b)))
      .map((Account) => ({ SignerEntry: { Account, SignerWeight: 1 } })),
  };
}

export const disableMasterKey = (issuer) =>
  ({ TransactionType: 'AccountSet', Account: issuer, SetFlag: AccountSetAsfFlags.asfDisableMaster });

export const xfn = (issuanceId, amount) => ({ mpt_issuance_id: issuanceId, value: String(amount) });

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
  return {
    transfer,
    id: p.transferId(transfer),
    transaction: {
      TransactionType: 'EscrowCreate', Account: sender, Destination: r.issuer, Sequence: sequence, Amount: xfn(r.issuanceId, transfer.amount),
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

/** Step 2, signed by the validators: register a transfer they saw locked on the other chain, as one new ticket. */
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

/** Step 5, signed by the validators: mint a transfer they saw burned, with the ticket of its registration. */
export function mint(r, { transfer, ticket, burnReceipt, supplyAfterBurn }) {
  const t = p.decodeTransfer(p.encodeTransfer(transfer));
  checkIncoming(r, t);
  const { address, tag } = accountOf(t.recipient);
  return {
    TransactionType: 'Payment', Account: r.issuer, Destination: address, ...(tag === undefined ? {} : { DestinationTag: tag }),
    Amount: xfn(r.issuanceId, t.amount), Sequence: 0, TicketSequence: ticket,
    Memos: [memo(MEMO_MINT, p.transferId(t) + p.evidenceHash(burnReceipt, supplyAfterBurn).slice(2))],
  };
}

/** Signed by the validators once the other chain refunded: use up the ticket, so it can never mint. */
export const cancelRegistration = (r, ticket) =>
  ({ TransactionType: 'AccountSet', Account: r.issuer, Sequence: 0, TicketSequence: ticket });

// ---------------------------------------------------------------- what validators verify

/** `entry` is the result of the `tx` command, API version 2. Returns the receipt the other chain gets. */
function finalized(entry, type) {
  need(entry.validated === true && entry.meta?.TransactionResult === 'tesSUCCESS', 'Not final and successful');
  need(entry.tx_json?.TransactionType === type, `Not a ${type}`);
  need(/^[0-9A-F]{64}$/i.test(entry.hash) && /^[0-9A-F]{64}$/i.test(entry.ledger_hash) && entry.ledger_index > 0, 'Incomplete transaction');
  // A transaction here carries exactly one burn, so its index is always zero.
  return { transactionReference: word(entry.hash), index: 0, blockNumber: entry.ledger_index, blockHash: word(entry.ledger_hash) };
}
const nodes = (entry, kind, type) => entry.meta.AffectedNodes.map((n) => n[kind]).filter((n) => n?.LedgerEntryType === type);
const isXfn = (r, amount, value) => same(amount?.mpt_issuance_id, r.issuanceId) && amount.value === String(value);

/** Step 1: the escrow is exactly the transfer it claims to be. */
export function verifyLock(r, entry) {
  const receipt = finalized(entry, 'EscrowCreate');
  const tx = entry.tx_json;
  const transfer = p.decodeTransfer(readMemo(tx, MEMO_TRANSFER));
  checkOutgoing(r, transfer);
  const sequence = tx.TicketSequence ?? tx.Sequence;
  need(tx.Destination === r.issuer && tx.FinishAfter === undefined, 'Not an escrow for this bridge');
  need(isXfn(r, tx.Amount, transfer.amount), 'The escrow holds something else');
  need(same(transfer.depositor, partyOf(tx.Account)) && transfer.nonce === nonceOf(tx.Account, sequence), 'Not the sender\'s own transfer');
  need(same(tx.Condition, `A0258020${transfer.hashlock.slice(2)}810120`), 'Another hashlock');
  need(BigInt(tx.CancelAfter) + BigInt(RIPPLE_EPOCH) === transfer.burnBefore, 'Another deadline');
  need(nodes(entry, 'CreatedNode', 'Escrow').length === 1, 'No escrow was created');
  return { transfer, id: p.transferId(transfer), sender: tx.Account, sequence, receipt };
}

function closedEscrow(r, entry, locked) {
  const [escrow, ...more] = nodes(entry, 'DeletedNode', 'Escrow');
  need(escrow && !more.length && entry.tx_json.Owner === locked.sender && entry.tx_json.OfferSequence === locked.sequence, 'Another escrow');
  need(isXfn(r, escrow.FinalFields.Amount, locked.transfer.amount), 'Another amount');
}

/** Step 4: the escrow of `locked`, from `verifyLock`, was burned. Returns the evidence both groups sign. */
export function verifyBurn(r, entry, locked) {
  const receipt = finalized(entry, 'EscrowFinish');
  closedEscrow(r, entry, locked);
  const issuance = nodes(entry, 'ModifiedNode', 'MPTokenIssuance');
  need(issuance.length === 1, 'The supply did not change');
  const [after, before] = [issuance[0].FinalFields.OutstandingAmount ?? 0, issuance[0].PreviousFields?.OutstandingAmount];
  need(before !== undefined && BigInt(before) - BigInt(after) === locked.transfer.amount, 'The supply did not fall by the amount');
  return { receipt, supplyAfterBurn: BigInt(after) };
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

/**
 * Before registering: why `transfer` could not be paid out right now, or null if it could. An account has to opt in
 * to XFN, and may insist on a destination tag. Refusing here is what lets the sender be refunded.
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
  if (!await ask({ command: 'ledger_entry', mptoken: { mpt_issuance_id: r.issuanceId, account: address } })) return 'the account has not opted in to XFN';
  const { node } = await ask({ command: 'ledger_entry', mpt_issuance: r.issuanceId });
  if (transfer.amount > p.MAX_SUPPLY - BigInt(node.OutstandingAmount ?? 0)) return 'the supply cap leaves no room';
  return null;
}

/**
 * Before registering: whether `id` was ever registered. The ledger would accept a second ticket for the same
 * transfer, so every validator must look, on a server with the issuer's full history.
 */
export async function wasRegistered(client, r, id) {
  let marker;
  do {
    const { result } = await client.request({ command: 'account_tx', account: r.issuer, ledger_index_min: -1, limit: 200, marker });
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
