// Calls the XFN programs on Solana: what wallets, relayers, validators and the deployment script need.
//
// Functions named after a step of a program return the instruction for it; `transaction` signs any number of them.
// The protocol's own hashes and signatures are in ../../protocol/protocol.mjs.
import {
  AccountRole, address, appendTransactionMessageInstructions, compileTransaction, createTransactionMessage, getAddressDecoder,
  getAddressEncoder, getBase58Encoder, getProgramDerivedAddress, partiallySignTransaction, setTransactionMessageFeePayer,
  setTransactionMessageLifetimeUsingBlockhash,
} from '@solana/kit';
import { getBytes, hexlify, sha256, toBeHex, toUtf8Bytes, concat } from 'ethers';
import * as p from '../../protocol/protocol.mjs';

export const CONTROLLER = address('9nLQtYHMWZPQa54teEjjgPujiP5METteKKxtrWZDUQjW');
export const BRIDGE = address('FyoQXJqQzUs8G8HUb1YvYTwHjaXGQkdzZ9gHu6eRhu5M');
export const TOKEN_PROGRAM = address('TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA');
export const ASSOCIATED_TOKEN_PROGRAM = address('ATokenGPvbdGVxr1b2hvZbsiqW5xWH25efTNsLJA8knL');
export const SYSTEM_PROGRAM = address('11111111111111111111111111111111');
const COMPUTE_BUDGET = address('ComputeBudget111111111111111111111111111111');
export const NONE = SYSTEM_PROGRAM; // The zero address stands for "nobody".
/** The same as a party. */
export const NOBODY = `0x${'0'.repeat(64)}`;

// ---------------------------------------------------------------- encoding (Borsh)

const little = (value, size) => getBytes(toBeHex(value, size)).reverse();
export const u8 = (v) => little(v, 1);
export const u16 = (v) => little(v, 2);
export const u32 = (v) => little(v, 4);
export const u64 = (v) => little(v, 8);
const bool = (v) => u8(v ? 1 : 0);
const fixed = (hex, size) => {
  const bytes = getBytes(hex);
  if (bytes.length !== size) throw new Error(`Expected ${size} bytes`);
  return bytes;
};
const word = (hex) => fixed(hex, 32);
const key = (a) => getAddressEncoder().encode(a);
const list = (items, encode) => [u32(items.length), ...items.map(encode)];
const join = (parts) => getBytes(concat(parts.flat(Infinity).map((part) => Uint8Array.from(part))));
const receipt = (r) => [word(r.transactionReference), u32(r.index), u64(r.blockNumber), word(r.blockHash)];
const transferFields = (t) => [
  word(toBeHex(t.nonce, 32)), word(t.depositor), word(t.recipient), u64(t.amount), u64(t.minimumRecipientAmount), word(t.hashlock),
  u64(t.refundAfter), u64(t.burnBefore),
];

class Reader {
  constructor(bytes, name) {
    this.bytes = bytes;
    this.at = 8;
    if (hexlify(bytes.slice(0, 8)) !== hexlify(discriminator('account', name))) throw new Error(`Not a ${name} account`);
  }
  take(size) { return this.bytes.slice(this.at, this.at += size); }
  number(size) { return BigInt(hexlify(this.take(size).reverse())); }
  u64() { return this.number(8); }
  word() { return hexlify(this.take(32)); }
  key() { return getAddressDecoder().decode(this.take(32)); }
  list(read) { return Array.from({ length: Number(this.number(4)) }, () => read()); }
}
const discriminator = (space, name) => getBytes(sha256(toUtf8Bytes(`${space}:${name}`))).slice(0, 8);

// ---------------------------------------------------------------- addresses

const pda = async (program, ...seeds) => (await getProgramDerivedAddress({
  programAddress: program, seeds: seeds.map((s) => (typeof s === 'string' ? toUtf8Bytes(s) : Uint8Array.from(s))),
}))[0];
/** An address as the 32 bytes that name it in a transfer, and back. */
export const partyOf = (a) => hexlify(Uint8Array.from(key(a)));
export const addressOf = (party) => getAddressDecoder().decode(getBytes(party));

export const configOf = (mint) => pda(CONTROLLER, 'config', key(mint));
export const bridgeOf = async (mint, creator, id) => pda(BRIDGE, 'bridge', key(await configOf(mint)), key(creator), u64(id));
export const vaultOf = (bridge) => pda(BRIDGE, 'vault', key(bridge));
export const chainOf = async (mint, chainId) => pda(CONTROLLER, 'chain', key(await configOf(mint)), u64(chainId));
export const depositOf = (bridge, depositor, sequence) => pda(BRIDGE, 'deposit', key(bridge), key(depositor), u64(sequence));
export const registrationOf = (bridge, id) => pda(BRIDGE, 'registration', key(bridge), word(id));
export const certificateOf = (bridge, digest) => pda(BRIDGE, 'certificate', key(bridge), word(digest));
export const tokenAccountOf = (mint, owner) => pda(ASSOCIATED_TOKEN_PROGRAM, key(owner), key(TOKEN_PROGRAM), key(mint));
const mintRecordOf = async (mint, id) => pda(CONTROLLER, 'mint', key(await configOf(mint)), word(id));
const burnRecordOf = async (mint, chainId, r) => pda(CONTROLLER, 'burn', key(await configOf(mint)),
  getBytes(sha256(concat([toBeHex(chainId, 8), r.transactionReference, toBeHex(r.index, 4)]))));

// ---------------------------------------------------------------- instructions

const r = (a) => ({ address: a, role: AccountRole.READONLY });
const w = (a) => ({ address: a, role: AccountRole.WRITABLE });
const s = (a) => ({ address: a, role: AccountRole.READONLY_SIGNER });
const sw = (a) => ({ address: a, role: AccountRole.WRITABLE_SIGNER });
const make = (programAddress, name, accounts, ...data) => ({ programAddress, accounts, data: join([discriminator('global', name), data]) });
/** An account that is left out is written as the program's own address. */
const optional = (program, meta) => meta ?? r(program);

export const computeLimit = (units) => ({ programAddress: COMPUTE_BUDGET, accounts: [], data: join([u8(2), u32(units)]) });
export const priorityFee = (microLamports) => ({ programAddress: COMPUTE_BUDGET, accounts: [], data: join([u8(3), u64(microLamports)]) });
/** A new token without a freeze authority. `mint` signs too: it is a new key pair, of no use afterwards. */
export const createMint = ({ payer, mint, mintAuthority, rent }) => [
  { programAddress: SYSTEM_PROGRAM, accounts: [sw(payer), sw(mint)], data: join([u32(0), u64(rent), u64(82), key(TOKEN_PROGRAM)]) },
  { programAddress: TOKEN_PROGRAM, accounts: [w(mint)], data: join([u8(20), u8(6), key(mintAuthority), u8(0)]) },
];
/**
 * Name and symbol for wallets and explorers, kept by Metaplex's program because the token program has no place for them.
 * `updateAuthority` can later add the address of a logo. It has no power over the token itself.
 */
export const METADATA_PROGRAM = address('metaqbxxUerdq28cj1RbAWkYQm3ybzjb6a8bt518x1s');
export const metadataOf = (mint) => pda(METADATA_PROGRAM, 'metadata', key(METADATA_PROGRAM), key(mint));
export const createMetadata = async ({ payer, mint, mintAuthority, updateAuthority, uri = '' }) => {
  const text = (value) => [u32(toUtf8Bytes(value).length), toUtf8Bytes(value)];
  return {
    programAddress: METADATA_PROGRAM,
    accounts: [w(await metadataOf(mint)), r(mint), s(mintAuthority), sw(payer), r(updateAuthority), r(SYSTEM_PROGRAM)],
    // CreateMetadataAccountV3: no royalties, creators, collection or uses; can be changed; no collection details.
    data: join([u8(33), text('FortisNet Token'), text('XFN'), text(uri), u16(0), u8(0), u8(0), u8(0), bool(true), u8(0)]),
  };
};
/** Does nothing if the account exists. */
export const createTokenAccount = async ({ payer, owner, mint }) => ({
  programAddress: ASSOCIATED_TOKEN_PROGRAM, data: u8(1),
  accounts: [sw(payer), w(await tokenAccountOf(mint, owner)), r(owner), r(mint), r(SYSTEM_PROGRAM), r(TOKEN_PROGRAM)],
});
export const transferXfn = async ({ mint, from, to, amount }) => ({
  programAddress: TOKEN_PROGRAM, data: join([u8(12), u64(amount), u8(6)]),
  accounts: [w(await tokenAccountOf(mint, from)), r(mint), w(to), s(from)],
});

/** The controller, which governs one token. */
export const controller = {
  initialize: async ({ payer, mintAuthority, admin, mint, genesisSupply }) => make(CONTROLLER, 'initialize', [
    sw(payer), s(mintAuthority), r(admin), w(mint), w(await configOf(mint)), w(await tokenAccountOf(mint, admin)), r(TOKEN_PROGRAM), r(SYSTEM_PROGRAM),
  ], u64(genesisSupply)),

  proposals: {
    admin: (a) => ({ slot: [0, 0], data: [u8(0), key(a)] }),
    bridgeMinter: (a) => ({ slot: [1, 0], data: [u8(1), key(a)], minter: a }),
    maxBridgeMint: (limit) => ({ slot: [2, 0], data: [u8(2), u64(limit)] }),
    chain: (id, kind) => ({ slot: [3, id], data: [u8(3), u64(id), u8(kind)], chain: id }),
  },
  pendingOf: async (mint, { slot }) => pda(CONTROLLER, 'proposal', key(await configOf(mint)), u8(slot[0]), u64(slot[1])),
  propose: async ({ admin, mint, proposal }) => make(CONTROLLER, 'propose', [
    sw(admin), r(await configOf(mint)), w(await controller.pendingOf(mint, proposal)), optional(CONTROLLER, proposal.minter && r(proposal.minter)), r(SYSTEM_PROGRAM),
  ], proposal.data),
  /** `payer` is who proposed it and gets the rent back. */
  cancel: async ({ caller, mint, proposal, payer }) => make(CONTROLLER, 'cancel', [
    s(caller), r(await configOf(mint)), w(await controller.pendingOf(mint, proposal)), w(payer),
  ]),
  activate: async ({ caller, mint, proposal, payer, newAdmin }) => (proposal.chain === undefined
    ? make(CONTROLLER, 'activate', [w(await configOf(mint)), w(await controller.pendingOf(mint, proposal)), w(payer), optional(CONTROLLER, newAdmin && s(newAdmin))])
    : make(CONTROLLER, 'activate_chain', [
      sw(caller), r(await configOf(mint)), w(await controller.pendingOf(mint, proposal)), w(payer), w(await chainOf(mint, proposal.chain)), r(SYSTEM_PROGRAM),
    ], u64(proposal.chain))),

  lowerMaxBridgeMint: ({ admin, mint, limit }) => administer(admin, mint, 'lower_max_bridge_mint', u64(limit)),
  clearBridgeMinter: ({ admin, mint }) => administer(admin, mint, 'clear_bridge_minter'),
  setPauser: ({ admin, mint, pauser }) => administer(admin, mint, 'set_pauser', key(pauser)),
  pause: ({ caller, mint }) => administer(caller, mint, 'pause'),
  unpause: ({ admin, mint }) => administer(admin, mint, 'unpause'),
  setBridgeFee: async ({ admin, mint, feeBps, treasury = NONE }) => make(CONTROLLER, 'set_bridge_fee', [
    s(admin), w(await configOf(mint)), treasury === NONE ? r(CONTROLLER) : r(await tokenAccountOf(mint, treasury)),
  ], u16(feeBps), key(treasury)),
};
const administer = async (admin, mint, name, ...data) => make(CONTROLLER, name, [s(admin), w(await configOf(mint))], ...data);

/** A list of validators, in the order in which `certify` numbers them. */
const validatorSet = ({ groupA, groupB, quorumA, quorumB }) => [
  u8(quorumA), u8(quorumB), list(groupA, (v) => fixed(v, 20)), list(groupB, (v) => fixed(v, 20)),
];

/** One route: the bridge of the token `mint` that `creator` set up under the number `id`. */
export class Bridge {
  static async at(mint, creator, id = 1) {
    const b = new Bridge();
    Object.assign(b, { mint, creator, id: BigInt(id), address: await bridgeOf(mint, creator, id), config: await configOf(mint) });
    b.vault = await vaultOf(b.address);
    b.party = partyOf(b.address);
    return b;
  }

  /**
   * `predecessor` only for a bridge that replaces another: `{ bridge, counterpart }`, the replaced bridge and the bridge
   * on the other chain that one was paired with, both as parties. It is permanent.
   */
  initialize({ localChainId, counterpartChainId, validators, predecessor }) {
    return make(BRIDGE, 'initialize', [
      sw(this.creator), r(this.config), r(this.mint), w(this.address), w(this.vault), r(TOKEN_PROGRAM), r(SYSTEM_PROGRAM),
    ], u64(this.id), u64(localChainId), u64(counterpartChainId), validatorSet(validators), word(predecessor?.bridge ?? NOBODY),
    word(predecessor?.counterpart ?? NOBODY));
  }

  async setCounterpart({ admin, counterpartChainId, bridge, token }) {
    return make(BRIDGE, 'set_counterpart', [s(admin), w(this.address), r(await chainOf(this.mint, counterpartChainId))], word(bridge), word(token));
  }

  // ---------------------------------------------------------------- certificates

  /**
   * What validators sign for one step, and where their signatures are collected. `state` is the bridge's account, from
   * `readBridge`; `evidence` is a receipt's hash.
   */
  async attestation({ state, stage, id, evidence, validUntil }) {
    const digest = p.attestationDigest({
      chainId: state.localChainId, bridge: this.party, stage, transferId: id, evidence, epoch: state.epoch, validUntil,
    });
    return { digest, stage, id, evidence, epoch: state.epoch, validUntil, address: await certificateOf(this.address, digest) };
  }

  /** `signatures` are `{ groupB, index, signature }`. About 10 fit in one transaction. */
  certify({ payer, attestation: a, signatures }) {
    const stages = ['LOCK_FINALIZED', 'REGISTRY_FINALIZED', 'AUTHORIZE_BURN', 'BURN_FINALIZED', 'REFUND_FINALIZED'];
    return make(BRIDGE, 'certify', [sw(payer), r(this.address), w(a.address), r(SYSTEM_PROGRAM)],
      word(a.digest), u8(stages.indexOf(a.stage)), word(a.id), word(a.evidence), u64(a.epoch), u64(a.validUntil),
      list(signatures, (x) => [bool(x.groupB), u8(x.index), fixed(x.signature, 65)]));
  }

  closeCertificate({ certificate, certificatePayer }) {
    return make(BRIDGE, 'close_certificate', [r(this.address), w(certificate), w(certificatePayer)]);
  }

  // ---------------------------------------------------------------- leaving Solana

  /** `sequence` is any number the sender has not used on this bridge. */
  async lock({ payer, depositor, sequence, recipient, amount, minimumRecipientAmount = 0n, hashlock, refundAfter, burnBefore }) {
    return make(BRIDGE, 'lock', [
      sw(payer), s(depositor), w(await tokenAccountOf(this.mint, depositor)), w(this.address), r(this.mint), w(this.vault),
      w(await depositOf(this.address, depositor, sequence)), r(TOKEN_PROGRAM), r(SYSTEM_PROGRAM),
    ], u64(sequence), word(recipient), u64(amount), u64(minimumRecipientAmount), word(hashlock), u64(refundAfter), u64(burnBefore));
  }

  markProcessing({ deposit, registryReceipt, certificate, certificatePayer }) {
    return make(BRIDGE, 'mark_processing', [r(this.address), w(deposit), w(certificate), w(certificatePayer)], receipt(registryReceipt));
  }

  async burn({ deposit, preimage, certificate, certificatePayer, counterpartChainId }) {
    return make(BRIDGE, 'burn', [
      w(this.address), w(deposit), w(certificate), w(certificatePayer), r(this.config), w(this.mint), r(await chainOf(this.mint, counterpartChainId)),
      w(this.vault), r(CONTROLLER), r(TOKEN_PROGRAM),
    ], word(preimage));
  }

  async refund({ deposit, depositor }) {
    return make(BRIDGE, 'refund', [
      w(this.address), w(deposit), r(this.mint), w(this.vault), r(depositor), w(await tokenAccountOf(this.mint, depositor)), r(TOKEN_PROGRAM),
    ]);
  }

  // ---------------------------------------------------------------- arriving on Solana

  async register({ payer, transfer, lockReceipt, certificate, certificatePayer }) {
    const id = p.transferId(transfer);
    return make(BRIDGE, 'register', [
      sw(payer), r(this.address), r(this.mint), w(await registrationOf(this.address, id)), w(certificate), w(certificatePayer),
      r(addressOf(transfer.recipient)), r(SYSTEM_PROGRAM),
    ], word(id), transferFields(transfer), receipt(lockReceipt));
  }

  /** The recipient's token account must exist: put `createTokenAccount` before this. `treasury` is needed while there is a fee. */
  async mintTransfer({ payer, id, recipient, counterpartChainId, burnReceipt, supplyAfterBurn, certificate, certificatePayer, treasury = NONE }) {
    return make(BRIDGE, 'mint', [
      sw(payer), w(this.address), w(await registrationOf(this.address, id)), w(certificate), w(certificatePayer), r(this.config), w(this.mint),
      r(await chainOf(this.mint, counterpartChainId)), w(await mintRecordOf(this.mint, id)), w(await burnRecordOf(this.mint, counterpartChainId, burnReceipt)),
      r(recipient), w(await tokenAccountOf(this.mint, recipient)), treasury === NONE ? r(BRIDGE) : w(await tokenAccountOf(this.mint, treasury)),
      r(CONTROLLER), r(TOKEN_PROGRAM), r(SYSTEM_PROGRAM),
    ], receipt(burnReceipt), u64(supplyAfterBurn));
  }

  /**
   * Mints a transfer that was burned on the other chain for the bridge this one replaced. `transfer` is the whole
   * transfer, from the replaced bridge's counterpart to the replaced bridge; the certificate is `BURN_FINALIZED` of this
   * bridge's validators for its unchanged ID, `p.transferId(transfer)`. Otherwise as `mintTransfer`.
   */
  async mintInherited({ payer, transfer, counterpartChainId, burnReceipt, supplyAfterBurn, certificate, certificatePayer, treasury = NONE }) {
    const [id, recipient] = [p.transferId(transfer), addressOf(transfer.recipient)];
    return make(BRIDGE, 'mint_inherited', [
      sw(payer), w(this.address), w(certificate), w(certificatePayer), r(this.config), w(this.mint), r(await chainOf(this.mint, counterpartChainId)),
      w(await mintRecordOf(this.mint, id)), w(await burnRecordOf(this.mint, counterpartChainId, burnReceipt)), r(recipient),
      w(await tokenAccountOf(this.mint, recipient)), treasury === NONE ? r(BRIDGE) : w(await tokenAccountOf(this.mint, treasury)),
      r(CONTROLLER), r(TOKEN_PROGRAM), r(SYSTEM_PROGRAM),
    ], transferFields(transfer), receipt(burnReceipt), u64(supplyAfterBurn));
  }

  async cancelRegistration({ id, refundReceipt, certificate, certificatePayer }) {
    return make(BRIDGE, 'cancel_registration', [
      r(this.address), w(await registrationOf(this.address, id)), w(certificate), w(certificatePayer),
    ], receipt(refundReceipt));
  }

  // ---------------------------------------------------------------- governance

  static proposals = {
    admin: (a) => ({ slot: 0, data: [u8(0), key(a)] }),
    validators: (v) => ({ slot: 1, data: [u8(1), validatorSet(v)] }),
  };
  pendingOf({ slot }) { return pda(BRIDGE, 'proposal', key(this.address), u8(slot)); }
  async propose({ admin, proposal }) {
    return make(BRIDGE, 'propose', [sw(admin), r(this.address), w(await this.pendingOf(proposal)), r(SYSTEM_PROGRAM)], proposal.data);
  }
  async cancel({ caller, proposal, payer }) {
    return make(BRIDGE, 'cancel', [s(caller), r(this.address), w(await this.pendingOf(proposal)), w(payer)]);
  }
  async activate({ proposal, payer, newAdmin }) {
    return make(BRIDGE, 'activate', [w(this.address), w(await this.pendingOf(proposal)), w(payer), optional(BRIDGE, newAdmin && s(newAdmin))]);
  }
  setGuardian({ admin, guardian }) { return make(BRIDGE, 'set_guardian', [s(admin), w(this.address)], key(guardian)); }
  async recoverExcess({ admin, recipientToken }) {
    return make(BRIDGE, 'recover_excess', [s(admin), r(this.address), r(this.mint), w(this.vault), w(recipientToken), r(TOKEN_PROGRAM)]);
  }
}

// ---------------------------------------------------------------- reading accounts

export function readConfig(bytes) {
  const x = new Reader(bytes, 'Config');
  return {
    mint: x.key(), admin: x.key(), pauser: x.key(), bridgeMinter: x.key(), treasury: x.key(), maxBridgeMint: x.u64(),
    bridgeFeeBps: Number(x.number(2)), paused: x.number(1) === 1n, proposalEpoch: x.u64(),
  };
}

export function readBridge(bytes) {
  const x = new Reader(bytes, 'Bridge');
  const state = {
    creator: x.key(), id: x.u64(), config: x.key(), mint: x.key(), admin: x.key(), guardian: x.key(), localChainId: x.u64(), counterpartChainId: x.u64(),
    counterpartType: Number(x.number(1)), counterpartBridge: x.word(), counterpartToken: x.word(), predecessor: x.word(), predecessorCounterpart: x.word(),
    totalLocked: x.u64(), totalBurned: x.u64(), totalMinted: x.u64(), totalInherited: x.u64(), totalRefunded: x.u64(), epoch: x.u64(), proposalEpoch: x.u64(),
  };
  x.take(2);
  const [quorumA, quorumB] = [Number(x.number(1)), Number(x.number(1))];
  const group = () => x.list(() => hexlify(x.take(20)));
  return { ...state, validators: { quorumA, quorumB, groupA: group(), groupB: group() } };
}

/** The transfer in a deposit account, with the fields the bridge fills in, as validators have to see it. */
export function readDeposit(bytes, bridge, state) {
  const x = new Reader(bytes, 'Deposit');
  x.take(32);
  const id = x.word();
  const status = ['locked', 'processing', 'burned', 'refunded'][Number(x.number(1))];
  const transfer = {
    sourceChainId: state.localChainId, sourceBridge: bridge.party, sourceToken: partyOf(bridge.mint), destinationChainId: state.counterpartChainId,
    destinationBridge: state.counterpartBridge, destinationToken: state.counterpartToken, nonce: BigInt(x.word()), depositor: x.word(),
    recipient: x.word(), amount: x.u64(), minimumRecipientAmount: x.u64(), hashlock: x.word(), refundAfter: x.u64(), burnBefore: x.u64(),
  };
  if (p.transferId(transfer) !== id) throw new Error('The deposit does not match its transfer ID');
  return { id, status, transfer };
}

export function readRegistration(bytes) {
  const x = new Reader(bytes, 'Registration');
  x.take(32);
  return { id: x.word(), status: ['awaiting burn', 'minted', 'cancelled'][Number(x.number(1))], recipient: x.key(), amount: x.u64() };
}

// ---------------------------------------------------------------- receipts and transactions

/** The signature of a transaction is 64 bytes, so the protocol names it by the SHA-256 of those. */
export const transactionReference = (signature) => sha256(Uint8Array.from(getBase58Encoder().encode(signature)));

/**
 * The receipt of one call of the bridge program, from the RPC method `getTransaction` with encoding `json`, commitment
 * `finalized`, and the block's hash. `name` is the instruction, such as `burn`. One transaction can hold several calls,
 * so `index` is the position of the call among all of the transaction's instructions, in the order they ran.
 */
export function receiptOf({ signature, transaction, blockhash, name, account }) {
  if (transaction.meta.err !== null) throw new Error('The transaction failed');
  const keys = [...transaction.transaction.message.accountKeys, ...(transaction.meta.loadedAddresses?.writable ?? []), ...(transaction.meta.loadedAddresses?.readonly ?? [])];
  const calls = transaction.transaction.message.instructions.flatMap((outer, i) => [
    outer, ...(transaction.meta.innerInstructions.find((inner) => Number(inner.index) === i)?.instructions ?? []),
  ]);
  const wanted = hexlify(discriminator('global', name));
  const index = calls.findIndex((call) => keys[call.programIdIndex] === BRIDGE && call.accounts.some((a) => keys[a] === account)
    && hexlify(Uint8Array.from(getBase58Encoder().encode(call.data)).slice(0, 8)) === wanted);
  if (index < 0) throw new Error(`No ${name} of ${account} in this transaction`);
  return {
    transactionReference: transactionReference(signature), index, blockNumber: BigInt(transaction.slot),
    blockHash: hexlify(Uint8Array.from(getBase58Encoder().encode(blockhash))),
  };
}

/** Signs instructions as one transaction. `signers` are key pairs; `lifetime` is from `getLatestBlockhash`. */
export function transaction({ instructions, payer, signers, lifetime }) {
  let message = setTransactionMessageFeePayer(payer, createTransactionMessage({ version: 0 }));
  message = setTransactionMessageLifetimeUsingBlockhash(lifetime, message);
  return partiallySignTransaction(signers, compileTransaction(appendTransactionMessageInstructions(instructions, message)));
}
