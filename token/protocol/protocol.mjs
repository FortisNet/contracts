// Version 1 of the XFN bridge protocol in JavaScript: what validators, relayers and wallets hash and sign.
// Byte for byte what `InterledgerBridge` computes on an EVM chain; `vectors.json` proves it.
import { AbiCoder, Signature, concat, getAddress, id as keccakText, isHexString, keccak256, sha256, toBeHex } from 'ethers';

/** Account layouts, as in `ChainTypes.sol`. */
export const EVM = 1;
export const RAW32 = 2;
export const TAGGED20 = 3;

const ASSIGNED = 1n << 32n;
/**
 * Governance-assigned IDs of chains without an EIP-155 one: 2^32 plus the SLIP-44 coin type. Test networks add
 * 2^40, so that a transfer can never name a test network by mistake.
 */
export const CHAIN_IDS = {
  xrpl: { mainnet: ASSIGNED + 144n, testnet: (1n << 40n) + ASSIGNED + 144n },
  stellar: { mainnet: ASSIGNED + 148n, testnet: (1n << 40n) + ASSIGNED + 148n },
  algorand: { mainnet: ASSIGNED + 283n, testnet: (1n << 40n) + ASSIGNED + 283n },
  solana: { mainnet: ASSIGNED + 501n, testnet: (1n << 40n) + ASSIGNED + 501n },
  cardano: { mainnet: ASSIGNED + 1815n, testnet: (1n << 40n) + ASSIGNED + 1815n },
};

/** 2 billion XFN. Amounts in the protocol always have 6 decimals. */
export const MAX_SUPPLY = 2_000_000_000n * 1_000_000n;

const abi = AbiCoder.defaultAbiCoder();
const WORD = /^0x[0-9a-fA-F]{64}$/;
const FIELDS = [
  ['sourceChainId', 'uint256'], ['sourceBridge', 'bytes32'], ['sourceToken', 'bytes32'],
  ['destinationChainId', 'uint256'], ['destinationBridge', 'bytes32'], ['destinationToken', 'bytes32'],
  ['nonce', 'uint256'], ['depositor', 'bytes32'], ['recipient', 'bytes32'], ['amount', 'uint256'],
  ['minimumRecipientAmount', 'uint256'], ['hashlock', 'bytes32'], ['refundAfter', 'uint64'], ['burnBefore', 'uint64'],
];
const RECEIPT = ['bytes32', 'uint256', 'uint256', 'bytes32'];
const receiptValues = (r) => [r.transactionReference, r.index, r.blockNumber, r.blockHash];

export const evmParty = (address) => `0x${'0'.repeat(24)}${getAddress(address).slice(2).toLowerCase()}`;

/** A 20-byte account, with a destination tag when `tag` is a number. */
export function taggedParty(account, tag) {
  if (!isHexString(account, 20)) throw new Error('The account must be 20 bytes');
  if (tag === undefined || tag === null) return `0x${'0'.repeat(24)}${account.slice(2).toLowerCase()}`;
  if (!Number.isInteger(tag) || tag < 0 || tag > 0xffffffff) throw new Error('A destination tag is a 32-bit number');
  return `0x01${toBeHex(tag, 4).slice(2)}${'0'.repeat(14)}${account.slice(2).toLowerCase()}`;
}

/** `ChainTypes.isValidParty`. */
export function isValidParty(party, chainType) {
  if (!WORD.test(party)) return false;
  const hex = party.slice(2).toLowerCase();
  const zero = (text) => /^0*$/.test(text);
  if (chainType === EVM) return zero(hex.slice(0, 24)) && !zero(hex.slice(24));
  if (chainType === RAW32) return !zero(hex);
  if (chainType !== TAGGED20 || zero(hex.slice(24)) || !zero(hex.slice(10, 24))) return false;
  return hex.startsWith('01') || zero(hex.slice(0, 10));
}

/** The 14 fields as Solidity encodes them: 448 bytes. Used where a chain has to carry a whole transfer. */
export const encodeTransfer = (transfer) => abi.encode(FIELDS.map(([, type]) => type), FIELDS.map(([name]) => transfer[name]));
export function decodeTransfer(data) {
  if (!isHexString(data, 32 * FIELDS.length)) throw new Error('Not an encoded transfer');
  const values = abi.decode(FIELDS.map(([, type]) => type), data);
  return Object.fromEntries(FIELDS.map(([name], i) => [name, values[i]]));
}

/** The transfer's ID, the same on both chains. */
export const transferId = (transfer) => keccak256(abi.encode(
  ['bytes32', ...FIELDS.map(([, type]) => type)],
  [keccakText('FNX_BRIDGE_TRANSFER_V1'), ...FIELDS.map(([name]) => transfer[name])],
));
export const receiptHash = (receipt) => keccak256(abi.encode(RECEIPT, receiptValues(receipt)));
export const evidenceHash = (receipt, supplyAfterBurn) =>
  keccak256(abi.encode([...RECEIPT, 'uint256'], [...receiptValues(receipt), supplyAfterBurn]));
export const hashlockOf = (preimage) => sha256(preimage);

/**
 * The digest validators sign. `bridge` is the address of an EVM bridge, or the 32-byte party of any other one,
 * which goes into the EIP-712 domain as `salt`. `stage` is a name such as `BURN_FINALIZED`.
 */
export function attestationDigest({ chainId, bridge, stage, transferId: id, evidence, epoch, validUntil }) {
  const isAddress = isHexString(bridge, 20);
  if (!isAddress && !WORD.test(bridge)) throw new Error('The bridge must be 20 or 32 bytes');
  const domain = keccak256(abi.encode(
    ['bytes32', 'bytes32', 'bytes32', 'uint256', isAddress ? 'address' : 'bytes32'],
    [
      keccakText(`EIP712Domain(string name,string version,uint256 chainId,${isAddress ? 'address verifyingContract' : 'bytes32 salt'})`),
      keccakText('FortisNet Interledger Bridge'), keccakText('1'), chainId, bridge,
    ],
  ));
  const message = keccak256(abi.encode(
    ['bytes32', 'bytes32', 'bytes32', 'bytes32', 'uint256', 'uint64'],
    [
      keccakText('Attestation(bytes32 stage,bytes32 transferId,bytes32 evidenceHash,uint256 validatorEpoch,uint64 validUntil)'),
      keccakText(stage), id, evidence, epoch, validUntil,
    ],
  ));
  return keccak256(concat(['0x1901', domain, message]));
}

/** Signs a digest with ethers signing keys. Signatures are ordered by address, as every bridge requires. */
export const signDigest = (digest, wallets) => [...wallets]
  .sort((a, b) => (BigInt(a.address) < BigInt(b.address) ? -1 : 1))
  .map((wallet) => Signature.from(wallet.signingKey.sign(digest)).serialized);
