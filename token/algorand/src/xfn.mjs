// Calls the XFN contracts on Algorand: what wallets, relayers and the deployment script need.
//
// The protocol's own hashes and signatures are in ../../protocol/protocol.mjs. Every function that sends returns the
// result of AlgoKit's client, with `txIds` and the method's `return`. A call pays the fees of what it calls in turn.
import fs from 'node:fs';
import { AlgorandClient, microAlgos } from '@algorandfoundation/algokit-utils';
import { AppClient } from '@algorandfoundation/algokit-utils/types/app-client';
import algosdk from 'algosdk';
import { concat, getBytes, hexlify, toBeHex } from 'ethers';
import * as p from '../../protocol/protocol.mjs';

const read = (name) => fs.readFileSync(new URL(`../artifacts/${name}.arc56.json`, import.meta.url), 'utf8');
export const CONTROLLER = read('Controller');
export const BRIDGE = read('Bridge');

/** ALGO, in millionths, that the network makes an application hold for each box: a base and a price per byte. */
const box = (key, value) => microAlgos(2_500 + 400 * (key + value));
export const STORAGE = {
  lock: box(33, 200),
  register: box(33, 64),
  mint: microAlgos(Number(box(33, 96).microAlgo + box(33, 32).microAlgo)),
};
/** Checking 24 signatures takes about 95 inner calls. This is only the most a call may pay. */
const MAX_FEE = microAlgos(200_000);

const hex = (bytes) => hexlify(Uint8Array.from(bytes));
/** An Algorand address as the 32 bytes that name it in a transfer, and back. */
export const partyOf = (address) => hex(algosdk.decodeAddress(String(address)).publicKey);
export const addressOf = (party) => algosdk.encodeAddress(getBytes(party));
/** An asset has a number instead of an address. */
export const assetParty = (assetId) => toBeHex(assetId, 32);
/** A list of validators as the bridge stores it. */
export const group = (addresses) => getBytes(concat([...addresses].sort((a, b) => (BigInt(a) < BigInt(b) ? -1 : 1))));

const receiptValue = (r) => ({
  transactionReference: getBytes(r.transactionReference), index: BigInt(r.index), blockNumber: BigInt(r.blockNumber),
  blockHash: getBytes(r.blockHash),
});
/** The eight fields of a transfer that the bridge is given. It fills in the chains, bridges and tokens itself. */
const transferValue = (t) => ({
  nonce: getBytes(toBeHex(t.nonce, 32)), depositor: getBytes(t.depositor), recipient: getBytes(t.recipient), amount: BigInt(t.amount),
  minimum_recipient_amount: BigInt(t.minimumRecipientAmount), hashlock: getBytes(t.hashlock), refund_after: BigInt(t.refundAfter),
  burn_before: BigInt(t.burnBefore),
});
const snake = (o) => Object.fromEntries(Object.entries(o).map(([k, v]) => [k.replace(/[A-Z]/g, (c) => `_${c.toLowerCase()}`), v]));

export class Xfn {
  /** `algorand` is an AlgoKit client that can sign for the accounts used as `sender`. */
  constructor(algorand, { controller, bridge }) {
    this.algorand = algorand;
    const client = (appSpec, appId) => new AppClient({ appId: BigInt(appId), appSpec, algorand });
    this.controller = client(CONTROLLER, controller);
    if (bridge) this.bridge = client(BRIDGE, bridge);
  }

  call(app, method, sender, args = []) {
    return app.send.call({
      method, sender, args, maxFee: MAX_FEE, coverAppCallInnerTransactionFees: true, populateAppCallResources: true, suppressLog: true,
    });
  }

  /** Several calls can wait in one block, so each names a different one with the time of the call. */
  #pay(sender, amount) {
    return this.algorand.createTransaction.payment({ sender, receiver: this.bridge.appAddress, amount, note: `${Date.now()} ${Math.random()}` });
  }

  /** The asset ID of XFN. */
  async asset() {
    return BigInt((await this.controller.state.global.getValue('xfn')) ?? 0);
  }

  /** What `opt in` needs: an account must do this once before it can hold XFN. */
  async optIn(sender) {
    return this.algorand.send.assetOptIn({ sender, assetId: await this.asset(), suppressLog: true });
  }

  // ---------------------------------------------------------------- leaving Algorand

  async lock({ sender, recipient, amount, minimumRecipientAmount = 0n, hashlock, refundAfter, burnBefore }) {
    const tokens = await this.algorand.createTransaction.assetTransfer({
      sender, receiver: this.bridge.appAddress, assetId: await this.asset(), amount: BigInt(amount), note: `${Date.now()} ${Math.random()}`,
    });
    const result = await this.call(this.bridge, 'lock', sender, [
      await this.#pay(sender, STORAGE.lock), tokens, getBytes(recipient), BigInt(minimumRecipientAmount), getBytes(hashlock),
      BigInt(refundAfter), BigInt(burnBefore),
    ]);
    return { ...result, id: hex(result.return) };
  }

  markProcessing({ sender, id, registryReceipt, certificate }) {
    return this.call(this.bridge, 'mark_processing', sender, [getBytes(id), snake(receiptValue(registryReceipt)), certificate]);
  }

  burn({ sender, id, preimage, certificate }) {
    return this.call(this.bridge, 'burn', sender, [getBytes(id), getBytes(preimage), certificate]);
  }

  refund({ sender, id }) {
    return this.call(this.bridge, 'refund', sender, [getBytes(id)]);
  }

  // ---------------------------------------------------------------- arriving on Algorand

  /** Refuse early, with a reason, what the bridge would refuse without one: a transfer that is not for it. */
  async checkIncoming(transfer) {
    const state = await this.route();
    const same = (a, b) => String(a).toLowerCase() === String(b).toLowerCase();
    if (BigInt(transfer.sourceChainId) !== state.counterpartChainId || !same(transfer.sourceBridge, state.counterpartBridge)
      || !same(transfer.sourceToken, state.counterpartToken) || BigInt(transfer.destinationChainId) !== state.localChainId
      || !same(transfer.destinationBridge, state.bridge) || !same(transfer.destinationToken, state.token)) {
      throw new Error('This transfer is for another pair of bridges');
    }
  }

  async register({ sender, transfer, lockReceipt, certificate }) {
    await this.checkIncoming(transfer);
    const result = await this.call(this.bridge, 'register', sender, [
      await this.#pay(sender, STORAGE.register), transferValue(transfer), snake(receiptValue(lockReceipt)), certificate,
    ]);
    return { ...result, id: hex(result.return) };
  }

  /** A call may name 8 accounts, assets, applications and boxes, and minting uses more. The call before it lends its own 8. */
  async #mint(sender, method, args) {
    return this.algorand.newGroup()
      .addAppCallMethodCall(await this.bridge.params.call({ method: 'party', sender, args: [], maxFee: microAlgos(1_000) }))
      .addAppCallMethodCall(await this.bridge.params.call({ method, sender, args, maxFee: MAX_FEE }))
      .send({ coverAppCallInnerTransactionFees: true, populateAppCallResources: true, suppressLog: true });
  }

  async mint({ sender, id, burnReceipt, supplyAfterBurn, certificate }) {
    return this.#mint(sender, 'mint', [await this.#pay(sender, STORAGE.mint), getBytes(id), snake(receiptValue(burnReceipt)), BigInt(supplyAfterBurn), certificate]);
  }

  /** Refuse early, with a reason, a transfer that was not on its way to the bridge this one replaced. */
  async checkInherited(transfer) {
    const state = await this.route();
    const same = (a, b) => String(a).toLowerCase() === String(b).toLowerCase();
    if (!state.predecessor) throw new Error('This bridge replaces no other bridge');
    if (BigInt(transfer.sourceChainId) !== state.counterpartChainId || !same(transfer.sourceBridge, state.predecessorCounterpart)
      || !same(transfer.sourceToken, state.counterpartToken) || BigInt(transfer.destinationChainId) !== state.localChainId
      || !same(transfer.destinationBridge, state.predecessor) || !same(transfer.destinationToken, state.token)) {
      throw new Error('This transfer was not on its way to the bridge that this one replaced');
    }
  }

  /**
   * Mint a transfer that was burned on the other chain for the bridge this one replaced. `transfer` is the whole
   * transfer as it was locked there, and the certificate is by both groups of this bridge, for the transfer's own ID.
   */
  async mintInherited({ sender, transfer, burnReceipt, supplyAfterBurn, certificate }) {
    await this.checkInherited(transfer);
    return this.#mint(sender, 'mint_inherited', [
      await this.#pay(sender, STORAGE.mint), transferValue(transfer), snake(receiptValue(burnReceipt)), BigInt(supplyAfterBurn), certificate,
    ]);
  }

  cancelRegistration({ sender, id, refundReceipt, certificate }) {
    return this.call(this.bridge, 'cancel_registration', sender, [getBytes(id), snake(receiptValue(refundReceipt)), certificate]);
  }

  // ---------------------------------------------------------------- what validators read and sign

  /**
   * Both ends of the route, as they are named in transfers. `predecessor` is the bridge here that this one replaces and
   * `predecessorCounterpart` the bridge that one was paired with; both are null for a bridge that replaces none.
   */
  async route() {
    const s = await this.bridge.state.global.getAll();
    const replaced = (party) => (/^0x0+$/.test(hex(party)) ? null : hex(party));
    return {
      localChainId: BigInt(s.local_chain_id), bridge: partyOf(this.bridge.appAddress), token: assetParty(BigInt(s.xfn)),
      counterpartChainId: BigInt(s.counterpart_chain_id), counterpartBridge: hex(s.counterpart_bridge),
      counterpartToken: hex(s.counterpart_token), epoch: BigInt(s.epoch),
      predecessor: replaced(s.predecessor), predecessorCounterpart: replaced(s.predecessor_counterpart),
    };
  }

  /** The transfer locked here under `id`, from the ledger, and its status: 1 locked, 2 processing, 3 burned, 4 refunded. */
  async deposit(id) {
    const [value, r] = await Promise.all([this.bridge.state.box.getMapValue('deposits', getBytes(id)), this.route()]);
    const t = value.transfer;
    return {
      status: Number(value.status),
      transfer: {
        sourceChainId: r.localChainId, sourceBridge: r.bridge, sourceToken: r.token, destinationChainId: r.counterpartChainId,
        destinationBridge: r.counterpartBridge, destinationToken: r.counterpartToken, nonce: BigInt(hex(t.nonce)),
        depositor: hex(t.depositor), recipient: hex(t.recipient), amount: t.amount, minimumRecipientAmount: t.minimum_recipient_amount,
        hashlock: hex(t.hashlock), refundAfter: t.refund_after, burnBefore: t.burn_before,
      },
    };
  }

  /** The receipt of a call made to the bridge directly, by transaction ID. Algorand blocks are final at once. */
  async receipt(txId) {
    const algod = this.algorand.client.algod;
    const { confirmedRound } = await algod.pendingTransactionInformation(txId).do();
    if (!confirmedRound) throw new Error('Not in a block');
    const { blockhash } = await algod.getBlockHash(confirmedRound).do();
    return { transactionReference: transactionReference(txId), index: 0, blockNumber: confirmedRound, blockHash: blockHashOf(blockhash) };
  }

  /** `a` and `b` are the ethers wallets of a quorum of each group, or empty for a group that does not sign. */
  async certify({ stage, id, evidence, a = [], b = [], validUntil }) {
    const { localChainId, bridge, epoch } = await this.route();
    const digest = p.attestationDigest({ chainId: localChainId, bridge, stage, transferId: id, evidence, epoch, validUntil });
    return certificate({ epoch, validUntil, signaturesA: p.signDigest(digest, a), signaturesB: p.signDigest(digest, b) });
  }
}

/** A certificate as the bridge takes it, from signatures in the order of their signers' addresses. */
export const certificate = ({ epoch, validUntil, signaturesA, signaturesB }) => ({
  epoch: BigInt(epoch), valid_until: BigInt(validUntil), signatures_a: getBytes(concat(signaturesA)), signatures_b: getBytes(concat(signaturesB)),
});

/** A transaction ID is the base32 text of 32 bytes. */
export function transactionReference(txId) {
  const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';
  let bits = 0n;
  if (!/^[A-Z2-7]{52}$/.test(txId)) throw new Error(`Not a transaction ID: ${txId}`);
  for (const c of txId) bits = (bits << 5n) | BigInt(alphabet.indexOf(c));
  return toBeHex(bits >> 4n, 32);
}
/** The node gives a block's hash as `blk-` and the same base32 text. */
const blockHashOf = (text) => transactionReference(String(text).replace(/^blk-/, ''));

export { AlgorandClient };
