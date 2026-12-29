"""Version 1 of the XFN bridge protocol, byte for byte as `InterledgerBridge` implements it on EVM chains.

Everything validators sign and both sides hash is the Solidity ABI encoding of fixed-size fields: one 32-byte
big-endian word per field. `../../protocol/vectors.json`, computed by the EVM contract itself, is what this is
tested against. Amounts have 6 decimals, here as everywhere.
"""

import typing

from algopy import Account, Asset, Bytes, FixedBytes, Struct, UInt64, op, subroutine, urange

Bytes32: typing.TypeAlias = FixedBytes[typing.Literal[32]]

MAX_SUPPLY = 2_000_000_000 * 10**6
CONFIG_DELAY = 2 * 24 * 60 * 60
"""Wait between proposing a sensitive change and activating it."""
PROPOSAL_WINDOW = 7 * 24 * 60 * 60
"""How long a proposal that is ready may still be activated."""

FIRST_ASSIGNED_CHAIN_ID = 2**32
"""Governance-assigned chain IDs start here; EIP-155 IDs are below. See `ChainTypes.sol`."""
MAINNET_CHAIN_ID = FIRST_ASSIGNED_CHAIN_ID + 283
TESTNET_CHAIN_ID = 2**40 + MAINNET_CHAIN_ID
MAINNET_GENESIS_HASH = b"\xc0a\xc4\xd8\xfc\x1d\xbd\xde\xd2\xd7`K\xe4V\x8e?m\x04\x19\x87\xac7\xbd\xe4\xb6 \xb5\xab9$\x8a\xdf"

# Account layouts, as in `ChainTypes.sol`.
UNREGISTERED = 0
EVM = 1
RAW32 = 2
TAGGED20 = 3

# The steps validators attest.
LOCK_FINALIZED = b"LOCK_FINALIZED"
REGISTRY_FINALIZED = b"REGISTRY_FINALIZED"
AUTHORIZE_BURN = b"AUTHORIZE_BURN"
BURN_FINALIZED = b"BURN_FINALIZED"
REFUND_FINALIZED = b"REFUND_FINALIZED"


class Route(Struct, frozen=True):
    """The six fields of a transfer that are the same for every transfer in one direction."""

    source_chain_id: UInt64
    source_bridge: Bytes32
    source_token: Bytes32
    destination_chain_id: UInt64
    destination_bridge: Bytes32
    destination_token: Bytes32


class Transfer(Struct, frozen=True):
    """The other eight fields."""

    nonce: Bytes32
    """A 256-bit number. Some chains use more than 64 bits."""
    depositor: Bytes32
    recipient: Bytes32
    amount: UInt64
    minimum_recipient_amount: UInt64
    hashlock: Bytes32
    """SHA-256 of the depositor's 32-byte secret."""
    refund_after: UInt64
    burn_before: UInt64


class Receipt(Struct, frozen=True):
    """Where a finalized event happened. See "Receipts" in `../../protocol/README.md`."""

    transaction_reference: Bytes32
    index: UInt64
    block_number: UInt64
    block_hash: Bytes32


@subroutine
def word(value: UInt64) -> Bytes:
    return op.bzero(24) + op.itob(value)


@subroutine
def is_zero(value: Bytes32) -> bool:
    return value.bytes == op.bzero(32)


@subroutine
def transfer_id(route: Route, t: Transfer) -> Bytes32:
    """`InterledgerBridge.computeTransferId`."""
    return Bytes32(
        op.keccak256(
            op.keccak256(b"FNX_BRIDGE_TRANSFER_V1")
            + word(route.source_chain_id)
            + route.source_bridge.bytes
            + route.source_token.bytes
            + word(route.destination_chain_id)
            + route.destination_bridge.bytes
            + route.destination_token.bytes
            + t.nonce.bytes
            + t.depositor.bytes
            + t.recipient.bytes
            + word(t.amount)
            + word(t.minimum_recipient_amount)
            + t.hashlock.bytes
            + word(t.refund_after)
            + word(t.burn_before)
        )
    )


@subroutine
def receipt_words(r: Receipt) -> Bytes:
    return r.transaction_reference.bytes + word(r.index) + word(r.block_number) + r.block_hash.bytes


@subroutine
def receipt_hash(r: Receipt) -> Bytes32:
    return Bytes32(op.keccak256(receipt_words(r)))


@subroutine
def evidence_hash(r: Receipt, supply_after_burn: UInt64) -> Bytes32:
    return Bytes32(op.keccak256(receipt_words(r) + word(supply_after_burn)))


@subroutine
def attestation_digest(
    chain_id: UInt64, bridge: Bytes32, stage: Bytes, id: Bytes32, evidence: Bytes32, epoch: UInt64, valid_until: UInt64
) -> Bytes:
    """The EIP-712 digest validators sign. The domain names the bridge in `salt`, because it has no 20-byte address."""
    domain = op.keccak256(
        op.keccak256(b"EIP712Domain(string name,string version,uint256 chainId,bytes32 salt)")
        + op.keccak256(b"FortisNet Interledger Bridge")
        + op.keccak256(b"1")
        + word(chain_id)
        + bridge.bytes
    )
    message = op.keccak256(
        op.keccak256(
            b"Attestation(bytes32 stage,bytes32 transferId,bytes32 evidenceHash,uint256 validatorEpoch,uint64 validUntil)"
        )
        + op.keccak256(stage)
        + id.bytes
        + evidence.bytes
        + word(epoch)
        + word(valid_until)
    )
    return op.keccak256(b"\x19\x01" + domain + message)


@subroutine
def require_signatures(digest: Bytes, signatures: Bytes, group: Bytes) -> None:
    """Each 65-byte signature must come from another member of `group`, a list of 20-byte Ethereum addresses.

    Both lists are in rising order of address, so one pass over the group finds every signer and none counts twice.
    """
    member = UInt64(0)
    for i in urange(0, signatures.length, 65):
        v = op.getbyte(signatures, i + 64)
        assert v == 27 or v == 28, "invalid signature"
        x, y = op.ecdsa_pk_recover(
            op.ECDSA.Secp256k1, digest, v - 27, op.extract(signatures, i, 32), op.extract(signatures, i + 32, 32)
        )
        signer = op.extract(op.keccak256(x + y), 12, 20)
        while member < group.length and op.extract(group, member, 20) != signer:
            member += 20
        assert member < group.length, "invalid signature"
        member += 20


@subroutine
def is_valid_party(party: Bytes32, chain_type: UInt64) -> bool:
    """`ChainTypes.isValidParty`."""
    data = party.bytes
    account = op.extract(data, 12, 20)
    if chain_type == RAW32:
        return data != op.bzero(32)
    if account == op.bzero(20):
        return False
    if chain_type == EVM:
        return op.extract(data, 0, 12) == op.bzero(12)
    # Flags, tag, seven reserved bytes, account.
    return (
        chain_type == TAGGED20
        and op.extract(data, 5, 7) == op.bzero(7)
        and (op.getbyte(data, 0) == 1 or op.extract(data, 0, 5) == op.bzero(5))
    )


@subroutine
def account_party(account: Account) -> Bytes32:
    """An account, or the account of an application: the 32 bytes of its address without the checksum."""
    return Bytes32(account.bytes)


@subroutine
def asset_party(asset: Asset) -> Bytes32:
    """An asset has a number instead of an address."""
    return Bytes32(word(asset.id))
