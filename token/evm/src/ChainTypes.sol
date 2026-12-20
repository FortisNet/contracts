// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

/// @title Chain types and party encoding for the XFN cross-chain protocol
/// @notice How accounts on each kind of chain are written as 32-byte "parties", and the chain-type
///         IDs the token's chain registry stores.
/// @dev A chain type is the shape of a chain's accounts, not the chain itself, so a new chain whose
///      accounts fit an existing layout needs only a registry entry. Contracts, the oracle, the remote
///      bridge and indexers must all apply the same encoding:
///
///      | Chain type | Encoding of a party in `bytes32`                                          |
///      |------------|---------------------------------------------------------------------------|
///      | EVM        | 12 zero bytes, then the 20-byte address (the `uint160` value)             |
///      | RAW32      | an opaque 32-byte account identifier, used as is; any non-zero value      |
///      | TAGGED20   | byte 0 flags (0 = no tag, 1 = destination tag present), bytes 1-4 the     |
///      |            | destination tag as a big-endian `uint32` (zero when absent), bytes 5-11   |
///      |            | zero, bytes 12-31 the 20-byte account identifier                          |
///
///      The 20-byte account of both EVM and TAGGED20 parties occupies the same low 160 bits. A zero
///      party is never valid on any chain.
///
///      How a source burn is referenced in `FortisNetToken.mintForBridge` does not depend on the
///      chain type; one rule covers every chain. `sourceBurnReference` is the source transaction's
///      identifier when that identifier is 32 bytes, and its SHA-256 digest when it is longer.
///      `sourceBurnIndex` is the position of the burn inside that transaction under the chain's own
///      ordering (a log index, an instruction index), and zero on a chain whose transactions carry
///      exactly one burn.
/// @custom:website https://fortisnet.io
/// @custom:contact support@fortisnet.io
/// @custom:security-contact security@fortisnet.io
/// @custom:version 1.0.0
library ChainTypes {
    /// @dev Zero is reserved so an unregistered chain reads as "no type" from storage.
    uint8 internal constant UNREGISTERED = 0;
    /// @dev Accounts are 20-byte addresses, as on this chain.
    uint8 internal constant EVM = 1;
    /// @dev Accounts are opaque 32-byte identifiers, such as a 32-byte public key.
    uint8 internal constant RAW32 = 2;
    /// @dev Accounts are 20-byte identifiers that may carry a 32-bit destination tag.
    uint8 internal constant TAGGED20 = 3;

    /// @dev Value of the flags byte of a TAGGED20 party when a destination tag is present.
    uint8 internal constant TAG_PRESENT = 1;

    error InvalidEvmParty(bytes32 party);

    /// @notice Whether `chainType` is one the protocol defines.
    function isKnown(uint8 chainType) internal pure returns (bool) {
        return chainType >= EVM && chainType <= TAGGED20;
    }

    /// @notice Encode an EVM address as a party.
    function evmParty(address account) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(account)));
    }

    /// @notice Whether `party` is a well-formed, non-zero EVM party.
    function isEvmParty(bytes32 party) internal pure returns (bool) {
        return party != bytes32(0) && uint256(party) >> 160 == 0;
    }

    /// @notice Decode an EVM party, reverting when the upper 12 bytes are not zero.
    function toEvmAddress(bytes32 party) internal pure returns (address) {
        if (!isEvmParty(party)) revert InvalidEvmParty(party);
        return address(uint160(uint256(party)));
    }

    /// @notice Encode a 20-byte account, with or without a destination tag, as a TAGGED20 party.
    function taggedParty(bytes20 accountId, bool hasTag, uint32 tag) internal pure returns (bytes32) {
        uint256 packed = uint256(uint160(accountId));
        if (hasTag) {
            packed |= uint256(TAG_PRESENT) << 248;
            packed |= uint256(tag) << 216;
        }
        return bytes32(packed);
    }

    /// @notice Whether `party` is a well-formed TAGGED20 party: known flags, zero reserved bytes, a
    ///         non-zero account, and a tag only when the flags announce one.
    function isTaggedParty(bytes32 party) internal pure returns (bool) {
        uint256 packed = uint256(party);
        uint8 flags = uint8(packed >> 248);
        uint32 tag = uint32(packed >> 216);
        uint256 reserved = (packed >> 160) & ((1 << 56) - 1);
        if (uint160(packed) == 0 || reserved != 0) return false;
        if (flags == 0) return tag == 0;
        return flags == TAG_PRESENT;
    }

    /// @notice Whether `party` is well formed for `chainType`.
    function isValidParty(bytes32 party, uint8 chainType) internal pure returns (bool) {
        if (chainType == EVM) return isEvmParty(party);
        if (chainType == RAW32) return party != bytes32(0);
        if (chainType == TAGGED20) return isTaggedParty(party);
        return false;
    }
}
