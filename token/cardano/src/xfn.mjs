// XFN on Cardano for wallets, relayers, validators and administrators: builds every transaction the two scripts
// accept and reads what they keep on the ledger.
//
// Functions that build take a Lucid Evolution instance with a wallet selected and a `deployment` (see `scripts`) and
// return an unfinished transaction, so the caller can add to it, then `complete()`, sign and submit.
//
// Times in transfers are in seconds, as in the protocol. A Cardano script cannot see the time, only the window in
// which its transaction is valid, so every builder with a deadline sets that window.
import fs from 'node:fs';
import { Trie } from '@aiken-lang/merkle-patricia-forestry';
import {
  Constr, Data, applyParamsToScript, credentialToAddress, credentialToRewardAddress, getAddressDetails, validatorToScriptHash,
} from '@lucid-evolution/lucid';
import { blake2b } from '@noble/hashes/blake2.js';
import { bech32 } from '@scure/base';
import { sha256 } from 'ethers';
import {
  MAX_SUPPLY, RAW32, evidenceHash, isValidParty, receiptHash, transferId,
} from '../../protocol/protocol.mjs';

// `../integration` runs scripts whose waiting time is seconds instead of days; nothing else may set this.
const blueprint = JSON.parse(fs.readFileSync(process.env.XFN_TEST_BLUEPRINT || new URL('../plutus.json', import.meta.url), 'utf8'));
/** The controller is in `validators/token`, the bridge in `validators/bridge`. */
const compiled = (name) => blueprint.validators.find(({ title }) => title.endsWith(`/${name}.${name}.spend`)).compiledCode;

/** Names of the tokens, as in `lib/xfn/token/names.ak` and `lib/xfn/bridge/names.ak`. */
export const NAMES = {
  xfn: '0014df1058464e',
  metadata: '000643b058464e',
  controller: Buffer.from('XFN_CONTROLLER').toString('hex'),
  bridge: Buffer.from('XFN_BRIDGE').toString('hex'),
};
export const CONFIG_DELAY = Number(process.env.XFN_TEST_DELAY || 172_800_000);
/** How long a proposal can be carried out once it is ready, in milliseconds. */
export const PROPOSAL_WINDOW = 604_800_000;
/** Ada kept in outputs of the scripts. The ledger asks for less, also when 32 new validators wait beside 32 current ones. */
const STATE_ADA = 15_000_000n;
const TRANSFER_ADA = 5_000_000n;
const PAYMENT_ADA = 2_000_000n;

// ---------------------------------------------------------------- hashes and parties

const strip = (text) => text.replace(/^0x/, '').toLowerCase();
const bytes = (text) => Buffer.from(strip(text), 'hex');
export const blake2b256 = (hex) => `0x${Buffer.from(blake2b(bytes(hex), { dkLen: 32 })).toString('hex')}`;
const uint = (value, size) => BigInt(value).toString(16).padStart(2 * size, '0');

/** The 32 bytes that stand for a Cardano address in a transfer. Not reversible: whoever registers a transfer needs the address. */
export function partyOf(address) {
  const details = getAddressDetails(address);
  if (!['Base', 'Enterprise'].includes(details.type)) throw new Error('Only base and enterprise addresses can be used');
  return blake2b256(details.address.hex);
}
export const tokenParty = (controllerHash) => blake2b256(controllerHash + NAMES.xfn);
export const nonceOf = ({ txHash, outputIndex }) => BigInt(blake2b256(txHash + uint(outputIndex, 4)));
/** `computeSourceBurnId`, as this chain's record of mints has it. */
export const burnIdOf = (chainId, { transactionReference, index }) => blake2b256(uint(chainId, 32) + strip(transactionReference) + uint(index, 32));

// ---------------------------------------------------------------- data

const make = (index) => (...fields) => new Constr(index, fields);
const none = make(1)();
const some = make(0);
const option = (value, encode) => (value === null || value === undefined ? none : some(encode(value)));
const optional = (data, decode) => (data.index === 0 ? decode(data.fields[0]) : null);
const bool = (value) => make(value ? 1 : 0)();
const hex = (value) => {
  if (!/^(0x)?([0-9a-fA-F]{2})*$/.test(value)) throw new Error('Not a hexadecimal value');
  return strip(value);
};
const outRef = ({ txHash, outputIndex }) => make(0)(txHash, BigInt(outputIndex));

/** { type: 'Key' | 'Script', hash } */
export const credentialData = ({ type, hash }) => make(type === 'Script' ? 1 : 0)(hash);
const credentialFrom = ({ index, fields: [hash] }) => ({ type: index === 1 ? 'Script' : 'Key', hash });
export function addressData(address) {
  const { paymentCredential, stakeCredential, type } = getAddressDetails(address);
  if (!['Base', 'Enterprise'].includes(type)) throw new Error('Only base and enterprise addresses can be used');
  return make(0)(credentialData(paymentCredential), option(stakeCredential, (stake) => make(0)(credentialData(stake))));
}
const addressFrom = (network) => ({ fields: [payment, stake] }) =>
  credentialToAddress(network, credentialFrom(payment), optional(stake, (inline) => credentialFrom(inline.fields[0])) ?? undefined);

const TRANSFER = ['sourceChainId', 'sourceBridge', 'sourceToken', 'destinationChainId', 'destinationBridge', 'destinationToken',
  'nonce', 'depositor', 'recipient', 'amount', 'minimumRecipientAmount', 'hashlock', 'refundAfter', 'burnBefore'];
const RECEIPT = ['transactionReference', 'index', 'blockNumber', 'blockHash'];
const NUMBERS = new Set(['sourceChainId', 'destinationChainId', 'nonce', 'amount', 'minimumRecipientAmount', 'refundAfter', 'burnBefore', 'index', 'blockNumber']);
const record = (names) => (value) => make(0)(...names.map((name) => (NUMBERS.has(name) ? BigInt(value[name]) : hex(value[name]))));
const recordFrom = (names) => ({ fields }) => Object.fromEntries(names.map((name, i) => [name, NUMBERS.has(name) ? fields[i] : `0x${fields[i]}`]));
const [transferData, transferFrom] = [record(TRANSFER), recordFrom(TRANSFER)];
const [receiptData, receiptFrom] = [record(RECEIPT), recordFrom(RECEIPT)];

/** { groupA, groupB: compressed keys, quorumA, quorumB } */
const validatorsData = (v) => make(0)(v.groupA.map(hex), v.groupB.map(hex), BigInt(v.quorumA), BigInt(v.quorumB));
const validatorsFrom = ({ fields: [a, b, quorumA, quorumB] }) => ({
  groupA: a.map((key) => `0x${key}`), groupB: b.map((key) => `0x${key}`), quorumA, quorumB,
});

/**
 * Validator signatures as the script takes them: one place for each member of a group, empty for those who did not
 * sign. `signatures` maps compressed keys to 65-byte signatures, as the other chains use them, or 64-byte ones.
 */
export function certificate({ validators, needs, epoch, validUntil, signatures }) {
  const signed = Object.fromEntries(Object.entries(signatures).map(([key, signature]) => [strip(key), strip(signature).slice(0, 128)]));
  const group = (name) => {
    if (!needs.includes(name)) return [];
    const keys = name === 'a' ? validators.groupA : validators.groupB;
    let missing = Number(name === 'a' ? validators.quorumA : validators.quorumB);
    // Exactly the quorum: the script takes no more.
    const places = keys.map((key) => (signed[strip(key)] && missing-- > 0 ? signed[strip(key)] : ''));
    if (missing > 0) throw new Error(`Group ${name.toUpperCase()} needs ${missing} more signatures`);
    return places;
  };
  return make(0)(BigInt(epoch), BigInt(validUntil), group('a'), group('b'));
}

const pendingData = (encode) => (list) => list.map(({ proposal, readyAt }) => make(0)(encode(proposal), BigInt(readyAt)));
const pendingFrom = (decode) => (list) => list.map(({ fields: [proposal, readyAt] }) => ({ proposal: decode(proposal), readyAt }));

/** Proposals are { kind, value }, with these kinds. */
const CONTROLLER_PROPOSALS = ['admin', 'minter', 'maxBridgeMint'];
const BRIDGE_PROPOSALS = ['admin', 'validators', 'counterpart'];
const controllerProposal = ({ kind, value }) => {
  const encode = { admin: credentialData, minter: hex, maxBridgeMint: BigInt }[kind];
  return make(CONTROLLER_PROPOSALS.indexOf(kind))(encode(value));
};
const controllerProposalFrom = ({ index, fields: [value] }) => {
  const kind = CONTROLLER_PROPOSALS[index];
  return { kind, value: kind === 'admin' ? credentialFrom(value) : value };
};
const counterpartData = ({ bridge, token, chainType }) => make(0)(hex(bridge), hex(token), BigInt(chainType));
const counterpartFrom = ({ fields: [bridge, token, chainType] }) => ({ bridge: `0x${bridge}`, token: `0x${token}`, chainType: Number(chainType) });
const bridgeProposal = ({ kind, value }) => {
  const encode = { admin: credentialData, validators: validatorsData, counterpart: counterpartData }[kind];
  return make(BRIDGE_PROPOSALS.indexOf(kind))(encode(value));
};
const bridgeProposalFrom = ({ index, fields: [value] }) => {
  const kind = BRIDGE_PROPOSALS[index];
  return { kind, value: { admin: credentialFrom, validators: validatorsFrom, counterpart: counterpartFrom }[kind](value) };
};

const controllerData = (s) => make(0)(
  credentialData(s.admin), credentialData(s.pauser), BigInt(s.supply), option(s.minter, hex), BigInt(s.maxBridgeMint), BigInt(s.bridgeFeeBps),
  option(s.treasury, addressData), bool(s.paused), hex(s.minted), pendingData(controllerProposal)(s.pending),
);
const controllerFrom = (network) => ({ fields: [admin, pauser, supply, minter, maxBridgeMint, bridgeFeeBps, treasury, paused, minted, pending] }) => ({
  admin: credentialFrom(admin), pauser: credentialFrom(pauser), supply, minter: optional(minter, (v) => v), maxBridgeMint, bridgeFeeBps,
  treasury: optional(treasury, addressFrom(network)), paused: paused.index === 1, minted, pending: pendingFrom(controllerProposalFrom)(pending),
});
const bridgeData = (s) => make(0)(make(0)(
  credentialData(s.admin), credentialData(s.guardian), validatorsData(s.validators), BigInt(s.epoch), option(s.counterpart, counterpartData),
  bool(s.closed), pendingData(bridgeProposal)(s.pending),
));
const bridgeFrom = ({ fields: [{ fields: [admin, guardian, validators, epoch, counterpart, closed, pending] }] }) => ({
  admin: credentialFrom(admin), guardian: credentialFrom(guardian), validators: validatorsFrom(validators), epoch,
  counterpart: optional(counterpart, counterpartFrom), closed: closed.index === 1, pending: pendingFrom(bridgeProposalFrom)(pending),
});
const depositData = (d) => make(1)(make(0)(transferData(d.transfer), addressData(d.depositor), option(d.registryReceiptHash, hex)));
const depositFrom = (network) => ({ fields: [{ fields: [transfer, depositor, evidence] }] }) => ({
  transfer: transferFrom(transfer), depositor: addressFrom(network)(depositor), registryReceiptHash: optional(evidence, (v) => `0x${v}`),
});
const registrationData = (r) => make(2)(make(0)(transferData(r.transfer), addressData(r.recipient), receiptData(r.lockReceipt), addressData(r.registeredBy)));
const registrationFrom = (network) => ({ fields: [{ fields: [transfer, recipient, lockReceipt, registeredBy] }] }) => ({
  transfer: transferFrom(transfer), recipient: addressFrom(network)(recipient), lockReceipt: receiptFrom(lockReceipt), registeredBy: addressFrom(network)(registeredBy),
});

const cbor = (data) => Data.to(data);
const inline = (data) => ({ kind: 'inline', value: cbor(data) });
/** Marks a payment with the transfer it belongs to. */
const mark = (id) => inline(strip(id));

// ---------------------------------------------------------------- deployment

const network = (lucid) => lucid.config().network;

/** The controller as it goes on the ledger, with its seed and nonce put in. The ID of the policy is the hash of this. */
export const controllerApplied = (seed, nonce = '') => applyParamsToScript(compiled('controller'), [outRef(seed), strip(nonce ?? '')]);
/** `nonce` is a byte string in hexadecimal that the script ignores. It only gives the policy another ID. */
export function controllerScript(lucid, seed, nonce = '') {
  const script = { type: 'PlutusV3', script: controllerApplied(seed, nonce) };
  const hash = validatorToScriptHash(script);
  return { script, hash, address: credentialToAddress(network(lucid), { type: 'Script', hash }), nonce: strip(nonce ?? '') };
}
/**
 * `predecessor` is the bridge that this one replaces, if any: `{ bridge, counterpart }`, the parties of that bridge and
 * of the bridge on the other chain it was paired with.
 */
export function bridgeScript(lucid, { seed, controller, localChainId, counterpartChainId, predecessor = null }) {
  const replaced = option(predecessor, ({ bridge, counterpart }) => make(0)(hex(bridge), hex(counterpart)));
  const script = {
    type: 'PlutusV3',
    script: applyParamsToScript(compiled('bridge'), [outRef(seed), controller, BigInt(localChainId), BigInt(counterpartChainId), replaced]),
  };
  const hash = validatorToScriptHash(script);
  const credential = { type: 'Script', hash };
  return {
    script, hash, address: credentialToAddress(network(lucid), credential), rewardAddress: credentialToRewardAddress(network(lucid), credential),
    localChainId: BigInt(localChainId), counterpartChainId: BigInt(counterpartChainId), predecessor,
  };
}

/** CIP-68 metadata, which wallets read from the ledger itself. */
export const METADATA = {
  name: 'XFN',
  description: 'FortisNet Token (XFN) is a multichain digital token designed for the AI agent economy.',
  ticker: 'XFN', url: 'https://token.fortisnet.io', decimals: 6n,
  logo: 'https://fortisnet.io/assets/logos/fortis-favicon.svg',
  // Not one of the standard's own properties. It allows more, and wallets that do not know one leave it out.
  github: 'https://github.com/FortisNet',
};
const text = (value) => Buffer.from(value, 'utf8').toString('hex');
export const metadataData = () => make(0)(
  // Version 1, and nothing of our own in the third place, which the standard wants there all the same.
  new Map(Object.entries(METADATA).map(([key, value]) => [text(key), typeof value === 'bigint' ? value : text(value)])), 1n, make(0)(),
);

const unit = (script, name) => script.hash + strip(name);

/** The fingerprint of an asset (CIP-14), by which explorers and wallets name it: `asset1...`. */
export const fingerprint = (policy, name = '') => bech32.encode('asset', bech32.toWords(blake2b(bytes(`${strip(policy)}${strip(name)}`), { dkLen: 20 })));

/**
 * A message for whoever reads the transaction (CIP-20): what was done, in words. Nothing checks it; what counts is the
 * transaction itself. Each line is at most 64 bytes, as metadata has to be.
 */
const MESSAGE = 674;
const said = (tx, ...lines) => tx.attachMetadata(MESSAGE, { msg: lines.flatMap((line) => String(line).match(/.{1,64}/g) ?? []) });
const inWords = (value) => (typeof value === 'object' && value !== null
  ? JSON.stringify(value, (_, v) => (typeof v === 'bigint' ? String(v) : v)) : String(value));

/**
 * What the Cardano Token Registry (CIP-26) is told about XFN, which is what its own metadata says. The registry takes
 * a name of up to 50 characters, a description of up to 500, a ticker of 2 to 9 and at most 19 decimals.
 */
export function registryEntry(controller) {
  const { name, description, ticker, url, decimals } = METADATA;
  if (name.length > 50 || description.length > 500 || !/^.{2,9}$/.test(ticker) || url.length > 250 || decimals > 19n || !url.startsWith('https://')) {
    throw new Error('The metadata does not fit the registry');
  }
  const subject = `${strip(controller.hash)}${NAMES.xfn}`.toLowerCase();
  return { subject, fingerprint: fingerprint(controller.hash, NAMES.xfn), name, description, ticker, url, decimals: Number(decimals) };
}
const EMPTY_TRIE = '0'.repeat(64);

/** Issues XFN. Works once: the script's name depends on `seed`, which this spends. */
export function createToken(lucid, { seed, admin, genesis, recipient, nonce = '' }) {
  const controller = controllerScript(lucid, seed, nonce);
  const state = {
    admin, pauser: admin, supply: genesis, minter: null, maxBridgeMint: 1_000_000n * 1_000_000n, bridgeFeeBps: 0n, treasury: null, paused: false,
    minted: EMPTY_TRIE, pending: [],
  };
  return lucid.newTx().collectFrom([seed]).attach.MintingPolicy(controller.script)
    .mintAssets({ [unit(controller, NAMES.xfn)]: genesis, [unit(controller, NAMES.metadata)]: 1n, [unit(controller, NAMES.controller)]: 1n }, cbor(make(0)()))
    .pay.ToContract(controller.address, inline(controllerData(state)), { lovelace: STATE_ADA, [unit(controller, NAMES.controller)]: 1n })
    .pay.ToContract(controller.address, inline(metadataData()), { lovelace: TRANSFER_ADA, [unit(controller, NAMES.metadata)]: 1n })
    .pay.ToAddress(recipient, { lovelace: PAYMENT_ADA, [unit(controller, NAMES.xfn)]: genesis })
    .attachMetadata(MESSAGE, { msg: ['XFN is created', `policy ${controller.hash}`, `genesis supply ${genesis} units of XFN`] });
}

/** Creates a bridge and registers the reward account through which it works with the controller. */
export function createBridge(lucid, { bridge, seed, admin, validators }) {
  const state = { admin, guardian: admin, validators, epoch: 1n, counterpart: null, closed: false, pending: [] };
  return lucid.newTx().collectFrom([seed]).attach.MintingPolicy(bridge.script)
    .mintAssets({ [unit(bridge, NAMES.bridge)]: 1n }, cbor(make(0)()))
    .pay.ToContract(bridge.address, inline(bridgeData(state)), { lovelace: STATE_ADA, [unit(bridge, NAMES.bridge)]: 1n })
    .register.Stake(bridge.rewardAddress, cbor(0n));
}

/**
 * About how much ada, in lovelace, a deployer needs to create the controller or the bridge and to publish its script:
 * what stays in the outputs, most of it with the published script, the deposit of the bridge's account, and room for
 * the fees. `perByte` is the ledger's price of a byte in an output.
 */
export function adaToDeploy(name, perByte = 4310n) {
  const published = (BigInt(compiled(name).length / 2) + 300n) * BigInt(perByte);
  const kept = name === 'controller' ? STATE_ADA + TRANSFER_ADA + PAYMENT_ADA : STATE_ADA + 2_000_000n;
  return kept + published + 5_000_000n;
}

/**
 * Publishes a script, so that transactions can refer to it instead of carrying it. It is kept at the controller's
 * address, from where only the administrator can take it and its ada back.
 */
export const publishScript = (lucid, controller, { script }) =>
  lucid.newTx().pay.ToContract(controller.address, undefined, undefined, script);

// ---------------------------------------------------------------- reading

async function holder(lucid, script, name) {
  const utxo = (await lucid.utxosAtWithUnit(script.address, unit(script, name)))[0];
  if (!utxo) throw new Error('Not found on the ledger');
  return utxo;
}
/** What a CIP-68 metadata datum says, as text and numbers, or null if it is not one. */
export function metadataFrom(datum) {
  let data;
  try { data = Data.from(datum); } catch { return null; }
  if (data?.index !== 0 || data.fields.length !== 3 || !(data.fields[0] instanceof Map)) return null;
  const [map, version] = data.fields;
  const read = (value) => (typeof value === 'string' ? Buffer.from(value, 'hex').toString('utf8') : value);
  return { version, values: Object.fromEntries([...map].map(([key, value]) => [read(key), read(value)])) };
}
/** The token's metadata as the ledger holds it, for good. Wallets read the name, the decimals and the logo from it. */
export async function tokenMetadata(lucid, controller) {
  const utxo = await holder(lucid, controller, NAMES.metadata);
  return { utxo, ...(metadataFrom(utxo.datum ?? '') ?? { version: null, values: null }) };
}
export async function controllerState(lucid, controller) {
  const utxo = await holder(lucid, controller, NAMES.controller);
  return { utxo, state: controllerFrom(network(lucid))(Data.from(utxo.datum)) };
}
export async function bridgeState(lucid, bridge) {
  const utxo = await holder(lucid, bridge, NAMES.bridge);
  return { utxo, state: bridgeFrom(Data.from(utxo.datum)) };
}
export async function depositOf(lucid, bridge, id) {
  const utxo = await holder(lucid, bridge, id);
  const data = Data.from(utxo.datum);
  if (data.index !== 1) throw new Error('This transfer does not leave Cardano');
  return { utxo, deposit: depositFrom(network(lucid))(data) };
}
export async function registrationOf(lucid, bridge, id) {
  const utxo = await holder(lucid, bridge, id);
  const data = Data.from(utxo.datum);
  if (data.index !== 2) throw new Error('This transfer does not arrive on Cardano');
  return { utxo, registration: registrationFrom(network(lucid))(data) };
}

// ---------------------------------------------------------------- transfers

/** How long transactions with a deadline stay valid. A proposal's two days start when its window ends. */
export const settings = { windowMinutes: 15 };

/** Sets the window of a transaction: from a moment ago, for that long, but not past `until` (in seconds). */
function within(lucid, tx, { until = Infinity, from = 0 }) {
  const now = lucid.slotToUnixTime(lucid.currentSlot()) - 60_000;
  const start = Math.max(now, Number(from) * 1000);
  const end = Math.floor(Math.min(start + settings.windowMinutes * 60_000, Number(until) * 1000) / 1000) * 1000;
  if (end <= start) throw new Error('The deadline has passed');
  return { tx: tx.validFrom(start).validTo(end), end };
}

/** What the scripts would refuse, said in words. */
function checkTerms(t) {
  const amount = BigInt(t.amount);
  if (amount <= 0n || amount > MAX_SUPPLY) throw new Error('The amount is out of range');
  if (BigInt(t.minimumRecipientAmount) < 0n || BigInt(t.minimumRecipientAmount) > amount) throw new Error('The minimum is more than the amount');
  if (!isValidParty(t.hashlock, RAW32)) throw new Error('The hashlock must be 32 bytes and not zero');
  if (BigInt(t.refundAfter) <= 0n || BigInt(t.burnBefore) <= BigInt(t.refundAfter)) throw new Error('The deadlines are out of order');
}

/** Step 1 of leaving Cardano: locks XFN. Returns the transaction with the transfer and its ID. */
export async function lock(lucid, { controller, bridge, refs }, terms) {
  const { utxo: stateUtxo, state } = await bridgeState(lucid, bridge);
  if (!state.counterpart) throw new Error('The bridge is not paired yet');
  if (state.closed) throw new Error(CLOSED);
  const { counterpart } = state;
  if (!isValidParty(terms.recipient, counterpart.chainType) || [counterpart.bridge, counterpart.token].includes(terms.recipient.toLowerCase())) {
    throw new Error('Not a recipient on the other chain');
  }
  const depositor = await lucid.wallet().address();
  const xfn = unit(controller, NAMES.xfn);
  const utxos = await lucid.wallet().getUtxos();
  // Any output will do as the source of the nonce, as long as the transaction spends it.
  const spent = utxos.find((utxo) => utxo.assets[xfn]);
  if (!spent) throw new Error('The wallet has no XFN');
  const transfer = {
    sourceChainId: bridge.localChainId, sourceBridge: partyOf(bridge.address), sourceToken: tokenParty(controller.hash),
    destinationChainId: bridge.counterpartChainId, destinationBridge: counterpart.bridge, destinationToken: counterpart.token,
    nonce: nonceOf(spent), depositor: partyOf(depositor), recipient: terms.recipient, amount: BigInt(terms.amount),
    minimumRecipientAmount: BigInt(terms.minimumRecipientAmount ?? terms.amount), hashlock: terms.hashlock,
    refundAfter: BigInt(terms.refundAfter), burnBefore: BigInt(terms.burnBefore),
  };
  checkTerms(transfer);
  const id = transferId(transfer);
  const { tx } = within(lucid, lucid.newTx().readFrom([stateUtxo, refs.bridge]).collectFrom([spent])
    .mintAssets({ [unit(bridge, id)]: 1n }, cbor(make(1)(outRef(spent))))
    .pay.ToContract(
      bridge.address, inline(depositData({ transfer, depositor, registryReceiptHash: null })),
      { lovelace: TRANSFER_ADA, [unit(bridge, id)]: 1n, [xfn]: transfer.amount },
    ), { until: transfer.refundAfter });
  return { tx, transfer, id };
}

/** Step 3: group A attests the registration on the other chain. */
export async function markProcessing(lucid, { bridge, refs }, { id, receipt, certificate: signed, validUntil }) {
  const { utxo: stateUtxo } = await bridgeState(lucid, bridge);
  const { utxo, deposit } = await depositOf(lucid, bridge, id);
  return within(lucid, lucid.newTx().readFrom([stateUtxo, refs.bridge])
    .collectFrom([utxo], cbor(make(1)(receiptData(receipt), signed)))
    .pay.ToContract(bridge.address, inline(depositData({ ...deposit, registryReceiptHash: receiptHash(receipt) })), utxo.assets),
  { until: Math.min(Number(deposit.transfer.refundAfter), Number(validUntil)) }).tx;
}

const withoutToken = (utxo, script, id) => Object.fromEntries(Object.entries(utxo.assets).filter(([name]) => name !== unit(script, id)));

/** Step 4: burns the locked XFN, with the sender's secret and group B's authorization. */
export async function burn(lucid, { controller, bridge, refs }, { id, preimage, certificate: signed, validUntil }) {
  const [{ utxo: stateUtxo }, { utxo, deposit }, { utxo: controllerUtxo, state }] = await Promise.all([
    bridgeState(lucid, bridge), depositOf(lucid, bridge, id), controllerState(lucid, controller),
  ]);
  const { transfer } = deposit;
  if (sha256(preimage) !== transfer.hashlock) throw new Error('Not the secret of this transfer');
  const action = make(1)(strip(id), transfer.destinationChainId, transfer.amount);
  const next = { ...state, supply: state.supply - transfer.amount };
  return within(lucid, lucid.newTx().readFrom([stateUtxo, refs.bridge, refs.controller])
    .collectFrom([utxo], cbor(make(0)()))
    .collectFrom([controllerUtxo], cbor(make(0)(action, [])))
    .withdraw(bridge.rewardAddress, 0n, cbor(make(0)(action, make(0)(hex(preimage), signed))))
    .mintAssets({ [unit(bridge, id)]: -1n }, cbor(make(3)()))
    .mintAssets({ [unit(controller, NAMES.xfn)]: -transfer.amount }, cbor(make(1)()))
    .pay.ToContract(controller.address, inline(controllerData(next)), controllerUtxo.assets)
    .pay.ToAddressWithData(deposit.depositor, mark(id), { lovelace: utxo.assets.lovelace }),
  { until: Math.min(Number(transfer.burnBefore), Number(validUntil)) }).tx;
}

/** Returns a locked transfer to its sender after its deadline. Anyone may do it. */
export async function refund(lucid, { bridge, refs }, { id }) {
  const { utxo, deposit } = await depositOf(lucid, bridge, id);
  const from = deposit.registryReceiptHash ? deposit.transfer.burnBefore : deposit.transfer.refundAfter;
  return within(lucid, lucid.newTx().readFrom([refs.bridge])
    .collectFrom([utxo], cbor(make(2)()))
    .mintAssets({ [unit(bridge, id)]: -1n }, cbor(make(3)()))
    .pay.ToAddressWithData(deposit.depositor, mark(id), withoutToken(utxo, bridge, id)), { from }).tx;
}

/**
 * Step 2 of arriving on Cardano: opens a transfer that group A attests is locked on the other chain. `recipient` is
 * the full address whose party the transfer names. The ada put in here goes to the recipient with the XFN.
 */
export async function register(lucid, { controller, bridge, refs }, { transfer, recipient, lockReceipt, certificate: signed, validUntil }) {
  const { utxo: stateUtxo, state } = await bridgeState(lucid, bridge);
  if (state.closed) throw new Error(CLOSED);
  checkTerms(transfer);
  const wanted = {
    sourceChainId: bridge.counterpartChainId, sourceBridge: state.counterpart?.bridge, sourceToken: state.counterpart?.token,
    destinationChainId: bridge.localChainId, destinationBridge: partyOf(bridge.address), destinationToken: tokenParty(controller.hash),
    recipient: partyOf(recipient),
  };
  for (const [name, value] of Object.entries(wanted)) {
    if (String(transfer[name]).toLowerCase() !== String(value)) throw new Error(`The transfer is not for this route or recipient: ${name}`);
  }
  const id = transferId(transfer);
  const registeredBy = await lucid.wallet().address();
  return within(lucid, lucid.newTx().readFrom([stateUtxo, refs.bridge])
    .mintAssets({ [unit(bridge, id)]: 1n }, cbor(make(2)(signed)))
    .pay.ToContract(
      bridge.address, inline(registrationData({ transfer, recipient, lockReceipt, registeredBy })), { lovelace: TRANSFER_ADA, [unit(bridge, id)]: 1n },
    ), { until: Math.min(Number(transfer.refundAfter), Number(validUntil)) }).tx;
}

/**
 * Every transfer and burn minted so far, as the controller records them. Rebuild it from the ledger: each transaction
 * that spent the controller's state with a mint names the transfer and the burn in its redeemer.
 */
export class Minted {
  constructor(trie = new Trie()) { this.trie = trie; }
  /** The record after the given redeemers of the controller's state, oldest first. Only mints for the bridge add to it. */
  static async from(redeemers) {
    const minted = new Minted();
    for (const { id, burnId } of redeemers.map(mintIn).filter(Boolean)) await minted.add(id, burnId);
    return minted;
  }
  get root() { return (this.trie.hash ?? Buffer.alloc(32)).toString('hex'); }
  /** Adds a mint and returns the proofs, in the script's order, that it was new. */
  async add(id, burnId) {
    const proofs = [];
    for (const [key, value] of [[`00${strip(id)}`, burnId], [`01${strip(burnId)}`, id]]) {
      await this.trie.insert(bytes(key), bytes(value));
      const proof = await this.trie.prove(bytes(key));
      proofs.push(Data.from(proof.toCBOR().toString('hex')));
    }
    return proofs;
  }
  /** Takes a mint out again whose transaction did not reach the ledger. */
  async remove(id, burnId) {
    await this.trie.delete(bytes(`01${strip(burnId)}`));
    await this.trie.delete(bytes(`00${strip(id)}`));
  }
}

const CLOSED = 'The bridge is closed to new transfers';

/** The transfer and the burn that a redeemer of the controller's state mints, or null if it mints nothing. */
export function mintIn(redeemer) {
  const data = typeof redeemer === 'string' ? Data.from(redeemer) : redeemer;
  const action = data?.index === 0 ? data.fields[0] : null;
  if (action?.index !== 0) return null;
  const [id, sourceChainId, transactionReference, index] = action.fields;
  return { id: `0x${id}`, burnId: burnIdOf(sourceChainId, { transactionReference: `0x${transactionReference}`, index }) };
}

/**
 * Every mint for the bridge carries this note in its transaction's metadata: the transfer and the burn, as two texts.
 * The label is "XFN" as a number. Nothing on the ledger checks the note; `rebuildMinted` checks what it makes of them.
 */
export const MINT_NOTE = 5785166;
const noted = (tx, id, burnId) => tx.attachMetadata(MINT_NOTE, [strip(id), strip(burnId)]);

/**
 * The record of mints, rebuilt from the ledger alone: Kupo lists every transaction that spent the controller's state,
 * in order, and what each minted is read from the note it carries. The redeemer says the same, but Kupo (2.12) gives
 * the redeemers of a transaction to the wrong inputs, so they are not used. The result is checked against the state as
 * it is now, so a wrong or incomplete history is refused.
 */
export async function rebuildMinted(lucid, controller, kupoUrl) {
  const kupo = async (path) => {
    const answer = await fetch(`${kupoUrl.replace(/\/$/, '')}${path}`);
    if (!answer.ok) throw new Error(`Kupo answered ${answer.status}`);
    return answer.json();
  };
  const noteOf = async ({ slot_no: slot, transaction_id: id }) => {
    const note = (await kupo(`/metadata/${slot}?transaction_id=${id}`))[0]?.schema?.[MINT_NOTE]?.list?.map((item) => item.string);
    return note?.length === 2 && note.every((text) => /^[0-9a-f]{64}$/.test(text ?? '')) ? { id: `0x${note[0]}`, burnId: `0x${note[1]}` } : null;
  };
  const matches = await kupo(`/matches/${controller.hash}.${NAMES.controller}?order=oldest_first`);
  const made = new Map(matches.map((match) => [match.transaction_id, match]));
  const spending = new Set(matches.map((match) => match.spent_at?.transaction_id).filter(Boolean));
  const first = matches.filter((match) => !spending.has(match.transaction_id));
  if (first.length !== 1) throw new Error('The history of the state does not start in one place');
  const minted = new Minted();
  for (let at = first[0]; at?.spent_at; at = made.get(at.spent_at.transaction_id)) {
    const mint = await noteOf(at.spent_at);
    if (mint) await minted.add(mint.id, mint.burnId);
  }
  const { state } = await controllerState(lucid, controller);
  if (minted.root !== state.minted) {
    throw new Error('The history does not lead to the record on the ledger: a mint was made without its note, or with a wrong one');
  }
  return minted;
}

export const feeOf = (state, recipient, amount) => (
  state.treasury && state.treasury !== recipient ? (BigInt(amount) * state.bridgeFeeBps) / 10_000n : 0n);

/** Step 5: mints to the recipient once both groups attest the burn. `minted` is updated; if the transaction fails, `remove` it again. */
export async function mint(lucid, { controller, bridge, refs }, { id, receipt, supplyAfterBurn, certificate: signed, validUntil, minted }) {
  const [{ utxo: stateUtxo }, { utxo, registration }, { utxo: controllerUtxo, state }] = await Promise.all([
    bridgeState(lucid, bridge), registrationOf(lucid, bridge, id), controllerState(lucid, controller),
  ]);
  if (minted.root !== state.minted) throw new Error('The record of earlier mints is not the current one');
  const { transfer, recipient } = registration;
  const proofs = await minted.add(id, burnIdOf(transfer.sourceChainId, receipt));
  const action = make(0)(
    strip(id), transfer.sourceChainId, hex(receipt.transactionReference), BigInt(receipt.index), addressData(recipient), transfer.amount,
    transfer.minimumRecipientAmount,
  );
  const fee = feeOf(state, recipient, transfer.amount);
  const xfn = unit(controller, NAMES.xfn);
  const next = { ...state, supply: state.supply + transfer.amount, minted: minted.root };
  let tx = lucid.newTx().readFrom([stateUtxo, refs.bridge, refs.controller])
    .collectFrom([utxo], cbor(make(0)()))
    .collectFrom([controllerUtxo], cbor(make(0)(action, proofs)))
    .withdraw(bridge.rewardAddress, 0n, cbor(make(0)(action, make(1)(receiptData(receipt), BigInt(supplyAfterBurn), signed))))
    .mintAssets({ [unit(bridge, id)]: -1n }, cbor(make(3)()))
    .mintAssets({ [xfn]: transfer.amount }, cbor(make(1)()))
    .pay.ToContract(controller.address, inline(controllerData(next)), controllerUtxo.assets)
    .pay.ToAddressWithData(recipient, mark(id), { lovelace: utxo.assets.lovelace, [xfn]: transfer.amount - fee });
  if (fee > 0n) tx = tx.pay.ToAddressWithData(state.treasury, mark(id), { lovelace: PAYMENT_ADA, [xfn]: fee });
  return within(lucid, noted(tx, id, burnIdOf(transfer.sourceChainId, receipt)), { until: validUntil }).tx;
}

/**
 * Mints a transfer that was burned on the other chain for the bridge that this one replaced. That bridge can no longer
 * mint, so this one does, once both of its own groups attest the burn. `transfer` is the whole transfer, because this
 * bridge never registered it, and `recipient` the full address whose party it names.
 */
export async function mintInherited(lucid, { controller, bridge, refs }, { transfer, recipient, receipt, supplyAfterBurn, certificate: signed, validUntil, minted }) {
  const [{ utxo: stateUtxo, state: paired }, { utxo: controllerUtxo, state }] = await Promise.all([bridgeState(lucid, bridge), controllerState(lucid, controller)]);
  const wanted = {
    sourceChainId: bridge.counterpartChainId, sourceBridge: bridge.predecessor?.counterpart, sourceToken: paired.counterpart?.token,
    destinationChainId: bridge.localChainId, destinationBridge: bridge.predecessor?.bridge, destinationToken: tokenParty(controller.hash),
    recipient: partyOf(recipient),
  };
  for (const [name, value] of Object.entries(wanted)) {
    if (String(transfer[name]).toLowerCase() !== String(value).toLowerCase()) throw new Error(`Not a transfer for the bridge that this one replaced: ${name}`);
  }
  if (minted.root !== state.minted) throw new Error('The record of earlier mints is not the current one');
  const id = transferId(transfer);
  const proofs = await minted.add(id, burnIdOf(transfer.sourceChainId, receipt));
  const action = make(0)(
    strip(id), BigInt(transfer.sourceChainId), hex(receipt.transactionReference), BigInt(receipt.index), addressData(recipient), BigInt(transfer.amount),
    BigInt(transfer.minimumRecipientAmount),
  );
  const fee = feeOf(state, recipient, transfer.amount);
  const xfn = unit(controller, NAMES.xfn);
  const next = { ...state, supply: state.supply + BigInt(transfer.amount), minted: minted.root };
  const witness = make(2)(transferData(transfer), addressData(recipient), receiptData(receipt), BigInt(supplyAfterBurn), signed);
  let tx = lucid.newTx().readFrom([stateUtxo, refs.bridge, refs.controller])
    .collectFrom([controllerUtxo], cbor(make(0)(action, proofs)))
    .withdraw(bridge.rewardAddress, 0n, cbor(make(0)(action, witness)))
    .mintAssets({ [xfn]: BigInt(transfer.amount) }, cbor(make(1)()))
    .pay.ToContract(controller.address, inline(controllerData(next)), controllerUtxo.assets)
    .pay.ToAddressWithData(recipient, mark(id), { lovelace: PAYMENT_ADA, [xfn]: BigInt(transfer.amount) - fee });
  if (fee > 0n) tx = tx.pay.ToAddressWithData(state.treasury, mark(id), { lovelace: PAYMENT_ADA, [xfn]: fee });
  return within(lucid, noted(tx, id, burnIdOf(transfer.sourceChainId, receipt)), { until: validUntil }).tx;
}

/** Closes a transfer that both groups attest was refunded on the other chain. */
export async function cancelRegistration(lucid, { bridge, refs }, { id, receipt, certificate: signed, validUntil }) {
  const { utxo: stateUtxo } = await bridgeState(lucid, bridge);
  const { utxo, registration } = await registrationOf(lucid, bridge, id);
  return within(lucid, lucid.newTx().readFrom([stateUtxo, refs.bridge])
    .collectFrom([utxo], cbor(make(3)(receiptData(receipt), signed)))
    .mintAssets({ [unit(bridge, id)]: -1n }, cbor(make(3)()))
    .pay.ToAddressWithData(registration.registeredBy, mark(id), { lovelace: utxo.assets.lovelace }),
  { from: registration.transfer.burnBefore, until: validUntil }).tx;
}

/** Burns XFN from the wallet. Final. */
export const holderBurn = (lucid, { controller, refs }, amount) =>
  lucid.newTx().readFrom([refs.controller]).mintAssets({ [unit(controller, NAMES.xfn)]: -BigInt(amount) }, cbor(make(2)()));

export { evidenceHash, receiptHash, transferId };

// ---------------------------------------------------------------- governance

/** Adds what proves that `who` takes part: a signature, or a spent output of a native script. */
async function authorize(lucid, tx, who, nativeScript) {
  if (who.type === 'Key') return tx.addSignerKey(who.hash);
  if (!nativeScript || validatorToScriptHash(nativeScript) !== who.hash) throw new Error('The script of this account is needed');
  const [spent] = await lucid.utxosAt(who);
  if (!spent) throw new Error('This account needs an output with some ada to take part');
  return tx.collectFrom([spent]).attach.SpendingValidator(nativeScript).pay.ToAddress(spent.address, spent.assets);
}

const withProposal = (pending, proposal, readyAt) => [{ proposal, readyAt }, ...pending.filter((item) => item.proposal.kind !== proposal.kind)];
const withoutProposal = (pending, kind) => {
  const rest = pending.filter((item) => item.proposal.kind !== kind);
  if (rest.length === pending.length) throw new Error('No such proposal is waiting');
  return rest;
};

/**
 * A change to the controller (`target` 'controller') or the bridge ('bridge'). `change` is one of
 *   { propose: { kind, value } }, { cancel: kind }, { activate: kind }        both
 *   { lowerMaxBridgeMint }, { clearMinter: true }, { bridgeFee: { bps, treasury } }, { pauser }, { paused }   controller
 *   { announce: text }, or { announce: { say: text, label, content } } to carry other metadata as well      controller
 *   { guardian }, { closed }                                                  bridge
 * `signer` is who acts, if that is not the administrator: the pauser or the guardian. `nativeScript` is needed when a
 * multisig script acts. `expired` cancels a proposal of the controller whose window is over, which anyone may do.
 */
export async function govern(lucid, deployment, target, change, { signer, nativeScript, expired = false } = {}) {
  const isController = target === 'controller';
  const script = deployment[target];
  const { utxo, state } = await (isController ? controllerState : bridgeState)(lucid, script);
  const kinds = isController ? CONTROLLER_PROPOSALS : BRIDGE_PROPOSALS;
  const [name] = Object.keys(change);
  const value = change[name];
  // The redeemers of the two scripts are in a different order.
  const at = (controllerIndex, bridgeIndex) => make(isController ? controllerIndex : bridgeIndex);
  let who = signer ?? state.admin;
  let window = {};
  let redeemer;
  let next;
  const started = lucid.newTx().readFrom([deployment.refs[target]]);
  if (name === 'propose') {
    redeemer = at(1, 4)((isController ? controllerProposal : bridgeProposal)(value));
    next = (end) => ({ ...state, pending: withProposal(state.pending, value, end + CONFIG_DELAY) });
  } else if (name === 'cancel') {
    redeemer = at(2, 5)(BigInt(kinds.indexOf(value)));
    next = () => ({ ...state, pending: withoutProposal(state.pending, value) });
    if (expired) {
      if (!isController) throw new Error('Only a proposal of the controller is cleared away by anyone');
      const waiting = state.pending.find((item) => item.proposal.kind === value);
      if (!waiting) throw new Error('No such proposal is waiting');
      window = { from: Math.floor((Number(waiting.readyAt) + PROPOSAL_WINDOW) / 1000) + 1 };
      who = null;
    }
  } else if (name === 'activate') {
    const waiting = state.pending.find((item) => item.proposal.kind === value);
    if (!waiting) throw new Error('No such proposal is waiting');
    const { proposal: { value: wanted }, readyAt } = waiting;
    window = { from: Number(readyAt) / 1000 };
    redeemer = at(3, 6)(BigInt(kinds.indexOf(value)));
    who = value === 'admin' ? wanted : null;
    const pending = withoutProposal(state.pending, value);
    const deputy = isController ? 'pauser' : 'guardian';
    const same = state[deputy].hash === state.admin.hash && state[deputy].type === state.admin.type;
    next = () => ({
      admin: { ...state, admin: wanted, [deputy]: same ? wanted : state[deputy], pending: [] },
      validators: { ...state, validators: wanted, epoch: BigInt(state.epoch ?? 0) + 1n, pending },
      counterpart: { ...state, counterpart: wanted, pending },
      minter: { ...state, minter: wanted, pending },
      maxBridgeMint: { ...state, maxBridgeMint: wanted, pending },
    }[value]);
  } else {
    const [data, changed] = (isController ? {
      lowerMaxBridgeMint: () => [make(4)(BigInt(value)), { maxBridgeMint: value }],
      // A bridge that waits to be appointed is dropped with the one in office.
      clearMinter: () => [make(5)(), { minter: null, pending: state.pending.filter((item) => item.proposal.kind !== 'minter') }],
      bridgeFee: () => [make(6)(BigInt(value.bps), option(value.treasury, addressData)), { bridgeFeeBps: value.bps, treasury: value.treasury }],
      pauser: () => [make(7)(credentialData(value)), { pauser: value }],
      paused: () => [make(value ? 8 : 9)(), { paused: value }],
      // Changes nothing: the transaction is the administrator's word for what its metadata says.
      announce: () => [make(11)(), {}],
    } : {
      guardian: () => [make(7)(credentialData(value)), { guardian: value }],
      closed: () => [make(value ? 9 : 10)(), { closed: value }],
    })[name]();
    redeemer = data;
    next = () => ({ ...state, ...changed });
  }
  const { tx, end } = within(lucid, started, window);
  const carried = name === 'announce' && typeof value === 'object' ? value : null;
  let changed = said(tx.collectFrom([utxo], cbor(redeemer))
    .pay.ToContract(script.address, inline((isController ? controllerData : bridgeData)(next(end))), utxo.assets),
  `XFN ${target}: ${name}${expired ? ' (its time is over)' : ''}`, inWords(carried ? carried.say ?? '' : value));
  if (carried?.label !== undefined) {
    if (Number(carried.label) === MESSAGE) throw new Error('That label holds the message. Say it with `say`');
    changed = changed.attachMetadata(Number(carried.label), carried.content);
  }
  return who ? authorize(lucid, changed, who, nativeScript) : changed;
}

/** Takes back an output that was sent to one of the scripts by mistake, or a published script. Administrator only. */
export async function recover(lucid, deployment, target, utxo, { nativeScript } = {}) {
  const isController = target === 'controller';
  const { utxo: stateUtxo, state } = await (isController ? controllerState : bridgeState)(lucid, deployment[target]);
  const tx = said(
    lucid.newTx().readFrom([stateUtxo, deployment.refs[target]]).collectFrom([utxo], cbor(make(isController ? 10 : 8)())),
    `XFN ${target}: recover what was sent by mistake`, `${utxo.txHash}#${utxo.outputIndex}`,
  );
  return authorize(lucid, tx, state.admin, nativeScript);
}
