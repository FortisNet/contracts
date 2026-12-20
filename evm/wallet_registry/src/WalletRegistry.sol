// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

/// @title WalletRegistry for FortisNet Wallet
/// @author FortisNet (https://fortisnet.io)
///
/// @notice Hybrid classical and post-quantum authenticated storage.
///         Stores two per-user blobs (`wallets`, `contacts`). Each write needs
///         TWO signatures over the same op: an ECDSA/EIP-712 one recovering to
///         `owner`, and a post-quantum hash-based one (Winternitz OTS + Merkle,
///         "WOTS+") verified against `pqRoot`. Forging requires breaking both,
///         ECDSA and WOTS+ (pure keccak256, quantum-safe.
contract WalletRegistry {
    /// @notice A write's auth inputs in one struct (keeps entrypoints under the
    ///         EVM stack limit).
    struct PqAuth {
        uint256 deadline; // unix seconds; both signatures valid until then
        bytes ecdsaSignature; // 65-byte (r,s,v) EIP-712 signature
        bytes32[] wotsSignature; // LEN-element Winternitz signature
        bytes32[] merkleProof; // authentication path to `pqRoot`
    }

    /// @notice Which operation an authorized write performs - selects the
    ///         EIP-712 struct + WOTS op tag inside the `authorized` modifier.
    enum Op {
        Wallet,
        Contacts,
        Clear
    }

    // ---------------------------------------------------------------------
    // Storage — keyed by accountId = keccak256(owner, pqRoot)
    // ---------------------------------------------------------------------

    mapping(bytes32 => bytes) private _wallets;
    mapping(bytes32 => bytes) private _contacts;

    /// EIP-712 replay counter per account.
    mapping(bytes32 => uint256) private _nonce;
    /// Winternitz one-time leaf counter per account.
    mapping(bytes32 => uint256) private _leaf;

    /// Unix time (seconds) a blob was last written; 0 when unset or cleared.
    mapping(bytes32 => uint256) private _walletUpdatedAt;
    mapping(bytes32 => uint256) private _contactsUpdatedAt;

    /// Global counts of accounts currently holding a non-empty blob.
    uint256 private _walletCount;
    uint256 private _contactsCount;

    // ---------------------------------------------------------------------
    // WOTS parameters (W = 16 -> 4-bit digits over a 256-bit message)
    // ---------------------------------------------------------------------

    uint256 private constant W = 16;
    uint256 private constant LOG_W = 4;
    uint256 private constant CHAIN_MAX = 15; // W - 1
    uint256 private constant LEN1 = 64; // 256 / 4 message nibbles
    uint256 private constant LEN2 = 3; // checksum nibbles
    uint256 private constant LEN = LEN1 + LEN2; // 67 chains

    /// Longest a signature's `deadline` may sit in the future.
    uint256 private constant _MAX_DEADLINE = 5 minutes;

    // Cached EIP-712 domain separator (+ the chainId it was built for).
    uint256 private immutable _CACHED_CHAIN_ID;
    bytes32 private immutable _CACHED_DOMAIN_SEPARATOR;

    // ---------------------------------------------------------------------
    // EIP-712 (classical) domain + struct type hashes (each binds `pqRoot`)
    // ---------------------------------------------------------------------

    bytes32 private constant _EIP712_DOMAIN_TYPEHASH =
        keccak256(
            "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"
        );
    bytes32 private constant _UPDATE_WALLET_TYPEHASH =
        keccak256(
            "UpdateWallet(address owner,bytes32 pqRoot,bytes32 dataHash,uint256 nonce,uint256 deadline)"
        );
    bytes32 private constant _UPDATE_CONTACTS_TYPEHASH =
        keccak256(
            "UpdateContacts(address owner,bytes32 pqRoot,bytes32 dataHash,uint256 nonce,uint256 deadline)"
        );
    bytes32 private constant _CLEAR_TYPEHASH =
        keccak256(
            "Clear(address owner,bytes32 pqRoot,uint256 nonce,uint256 deadline)"
        );

    bytes32 private constant _NAME_HASH = keccak256(bytes("FortisWalletRegistry"));
    bytes32 private constant _VERSION_HASH = keccak256(bytes("3"));

    // ---------------------------------------------------------------------
    // Post-quantum (WOTS) domain separation
    // ---------------------------------------------------------------------

    bytes32 private constant _PQ_DOMAIN = keccak256("FortisWalletRegistry/pq/v3");
    bytes32 private constant _OP_WALLET = keccak256("SetWallet");
    bytes32 private constant _OP_CONTACTS = keccak256("SetContacts");
    bytes32 private constant _OP_CLEAR = keccak256("Clear");

    // ---------------------------------------------------------------------
    // Events / errors
    // ---------------------------------------------------------------------

    event WalletUpdated(address indexed owner, bytes32 indexed accountId, uint256 nonce);
    event ContactsUpdated(address indexed owner, bytes32 indexed accountId, uint256 nonce);
    event Cleared(address indexed owner, bytes32 indexed accountId, uint256 nonce);

    error InvalidSignature(); // ECDSA half failed
    error InvalidPqSignature(); // WOTS+/Merkle half failed
    error ZeroOwner();
    error InvalidRoot();
    error SignatureExpired();
    error DeadlineTooFar();
    error BadSignatureLength();

    constructor() {
        _CACHED_CHAIN_ID = block.chainid;
        _CACHED_DOMAIN_SEPARATOR = _buildDomainSeparator();
    }

    // ---------------------------------------------------------------------
    // Authorization (shared by every write)
    // ---------------------------------------------------------------------

    /// @notice Verify both signatures for `op` over (owner, pqRoot, dataHash) and
    ///         consume the account's nonce + one-time leaf, before the body runs.
    ///         `dataHash` must be 0 for {Op.Clear}.
    modifier authorized(
        Op op,
        address owner,
        bytes32 pqRoot,
        bytes32 dataHash,
        PqAuth calldata auth
    ) {
        _authorize(op, owner, pqRoot, dataHash, auth);
        _;
    }

    /// @dev The dual-signature check, in its own frame so the modifier inlines
    ///      cheaply (keeps entrypoints under the stack limit). Picks the EIP-712
    ///      struct hash + WOTS op tag from `op`.
    function _authorize(
        Op op,
        address owner,
        bytes32 pqRoot,
        bytes32 dataHash,
        PqAuth calldata auth
    ) private {
        bytes32 id = _accountId(owner, pqRoot);
        bytes32 structHash;
        bytes32 pqOp;
        if (op == Op.Wallet) {
            structHash =
                _walletStructHash(owner, pqRoot, dataHash, _nonce[id], auth.deadline);
            pqOp = _OP_WALLET;
        } else if (op == Op.Contacts) {
            structHash =
                _contactsStructHash(owner, pqRoot, dataHash, _nonce[id], auth.deadline);
            pqOp = _OP_CONTACTS;
        } else {
            structHash = keccak256(
                abi.encode(_CLEAR_TYPEHASH, owner, pqRoot, _nonce[id], auth.deadline)
            );
            pqOp = _OP_CLEAR;
        }
        _authEcdsa(owner, id, structHash, auth.deadline, auth.ecdsaSignature);
        _authWots(
            id,
            pqRoot,
            _pqMessage(pqOp, owner, dataHash, _leaf[id], auth.deadline),
            auth.wotsSignature,
            auth.merkleProof
        );
    }

    // ---------------------------------------------------------------------
    // Mutating entrypoints (require BOTH signatures; no registration)
    // ---------------------------------------------------------------------

    /// @notice Set the account's wallet blob (needs both signatures).
    function setWallet(
        address owner,
        bytes32 pqRoot,
        bytes calldata data,
        PqAuth calldata auth
    ) external authorized(Op.Wallet, owner, pqRoot, keccak256(data), auth) {
        _writeWallet(_accountId(owner, pqRoot), owner, data);
    }

    /// @notice Set the account's contacts blob (needs both signatures).
    function setContacts(
        address owner,
        bytes32 pqRoot,
        bytes calldata data,
        PqAuth calldata auth
    ) external authorized(Op.Contacts, owner, pqRoot, keccak256(data), auth) {
        _writeContacts(_accountId(owner, pqRoot), owner, data);
    }

    /// @notice Clear both blobs for the account (needs both signatures).
    function clear(
        address owner,
        bytes32 pqRoot,
        PqAuth calldata auth
    ) external authorized(Op.Clear, owner, pqRoot, bytes32(0), auth) {
        _clear(_accountId(owner, pqRoot), owner);
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    /// @notice The account id a (owner, pqRoot) pair maps to.
    function accountId(address owner, bytes32 pqRoot)
        public
        pure
        returns (bytes32)
    {
        return _accountId(owner, pqRoot);
    }

    function getWallets(address owner, bytes32 pqRoot)
        external
        view
        returns (bytes memory)
    {
        return _wallets[_accountId(owner, pqRoot)];
    }

    function getContacts(address owner, bytes32 pqRoot)
        external
        view
        returns (bytes memory)
    {
        return _contacts[_accountId(owner, pqRoot)];
    }

    /// @notice EIP-712 replay nonce the next ECDSA signature must sign.
    function getNonce(address owner, bytes32 pqRoot)
        external
        view
        returns (uint256)
    {
        return _nonce[_accountId(owner, pqRoot)];
    }

    /// @notice WOTS one-time leaf the next write must spend.
    function getLeaf(address owner, bytes32 pqRoot)
        external
        view
        returns (uint256)
    {
        return _leaf[_accountId(owner, pqRoot)];
    }

    function getWalletUpdatedAt(address owner, bytes32 pqRoot)
        external
        view
        returns (uint256)
    {
        return _walletUpdatedAt[_accountId(owner, pqRoot)];
    }

    function getContactsUpdatedAt(address owner, bytes32 pqRoot)
        external
        view
        returns (uint256)
    {
        return _contactsUpdatedAt[_accountId(owner, pqRoot)];
    }

    function getWalletCount() external view returns (uint256) {
        return _walletCount;
    }

    function getContactsCount() external view returns (uint256) {
        return _contactsCount;
    }

    function domainSeparatorEIP712() public view returns (bytes32) {
        if (block.chainid == _CACHED_CHAIN_ID) {
            return _CACHED_DOMAIN_SEPARATOR;
        }
        return _buildDomainSeparator();
    }

    /// @notice The EIP-712 digest a wallet-update ECDSA signature must sign.
    function hashUpdateWalletEIP712(
        address owner,
        bytes32 pqRoot,
        bytes calldata data,
        uint256 nonce,
        uint256 deadline
    ) external view returns (bytes32) {
        return
            _toTypedDataHash(
                _walletStructHash(owner, pqRoot, keccak256(data), nonce, deadline)
            );
    }

    /// @notice The EIP-712 digest a contacts-update ECDSA signature must sign.
    function hashUpdateContactsEIP712(
        address owner,
        bytes32 pqRoot,
        bytes calldata data,
        uint256 nonce,
        uint256 deadline
    ) external view returns (bytes32) {
        return
            _toTypedDataHash(
                _contactsStructHash(owner, pqRoot, keccak256(data), nonce, deadline)
            );
    }

    /// @notice The 256-bit message a wallet-update WOTS signature must sign.
    function walletPqMessage(
        address owner,
        bytes calldata data,
        uint256 leaf,
        uint256 deadline
    ) external view returns (bytes32) {
        return _pqMessage(_OP_WALLET, owner, keccak256(data), leaf, deadline);
    }

    /// @notice The 256-bit message a contacts-update WOTS signature must sign.
    function contactsPqMessage(
        address owner,
        bytes calldata data,
        uint256 leaf,
        uint256 deadline
    ) external view returns (bytes32) {
        return _pqMessage(_OP_CONTACTS, owner, keccak256(data), leaf, deadline);
    }

    /// @notice The 256-bit message a clear WOTS signature must sign.
    function clearPqMessage(address owner, uint256 leaf, uint256 deadline)
        external
        view
        returns (bytes32)
    {
        return _pqMessage(_OP_CLEAR, owner, bytes32(0), leaf, deadline);
    }

    // ---------------------------------------------------------------------
    // Authorization halves
    // ---------------------------------------------------------------------

    /// @dev Classical half: check owner/deadline, verify the EIP-712 ECDSA sig,
    ///      bump the nonce.
    function _authEcdsa(
        address owner,
        bytes32 id,
        bytes32 structHash,
        uint256 deadline,
        bytes calldata signature
    ) private {
        if (owner == address(0)) revert ZeroOwner();
        if (block.timestamp > deadline) revert SignatureExpired();
        if (deadline > block.timestamp + _MAX_DEADLINE) revert DeadlineTooFar();
        address signer = _recover(_toTypedDataHash(structHash), signature);
        if (signer == address(0) || signer != owner) revert InvalidSignature();
        unchecked {
            _nonce[id] += 1;
        }
    }

    /// @dev PQ half: verify the WOTS sig against `root` at the current leaf,
    ///      then consume the leaf (one-time, sequential).
    function _authWots(
        bytes32 id,
        bytes32 root,
        bytes32 message,
        bytes32[] calldata sig,
        bytes32[] calldata proof
    ) private {
        if (root == bytes32(0)) revert InvalidRoot();
        if (sig.length != LEN) revert BadSignatureLength();
        if (!_verifyWots(root, message, _leaf[id], sig, proof)) {
            revert InvalidPqSignature();
        }
        unchecked {
            _leaf[id] += 1;
        }
    }

    // ---------------------------------------------------------------------
    // Storage writers (split out so entrypoint stacks stay shallow)
    // ---------------------------------------------------------------------

    function _writeWallet(bytes32 id, address owner, bytes calldata data)
        private
    {
        bool had = _wallets[id].length != 0;
        _wallets[id] = data;
        _walletUpdatedAt[id] = block.timestamp;
        if (data.length != 0 && !had) {
            _walletCount++;
        } else if (data.length == 0 && had) {
            _walletCount--;
        }
        emit WalletUpdated(owner, id, _nonce[id] - 1);
    }

    function _writeContacts(bytes32 id, address owner, bytes calldata data)
        private
    {
        bool had = _contacts[id].length != 0;
        _contacts[id] = data;
        _contactsUpdatedAt[id] = block.timestamp;
        if (data.length != 0 && !had) {
            _contactsCount++;
        } else if (data.length == 0 && had) {
            _contactsCount--;
        }
        emit ContactsUpdated(owner, id, _nonce[id] - 1);
    }

    function _clear(bytes32 id, address owner) private {
        if (_wallets[id].length != 0) _walletCount--;
        if (_contacts[id].length != 0) _contactsCount--;
        delete _wallets[id];
        delete _contacts[id];
        delete _walletUpdatedAt[id];
        delete _contactsUpdatedAt[id];
        emit Cleared(owner, id, _nonce[id] - 1);
    }

    // ---------------------------------------------------------------------
    // EIP-712 helpers
    // ---------------------------------------------------------------------

    function _accountId(address owner, bytes32 pqRoot)
        private
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(owner, pqRoot));
    }

    function _walletStructHash(
        address owner,
        bytes32 pqRoot,
        bytes32 dataHash,
        uint256 nonce,
        uint256 deadline
    ) private pure returns (bytes32) {
        return
            keccak256(
                abi.encode(
                    _UPDATE_WALLET_TYPEHASH,
                    owner,
                    pqRoot,
                    dataHash,
                    nonce,
                    deadline
                )
            );
    }

    function _contactsStructHash(
        address owner,
        bytes32 pqRoot,
        bytes32 dataHash,
        uint256 nonce,
        uint256 deadline
    ) private pure returns (bytes32) {
        return
            keccak256(
                abi.encode(
                    _UPDATE_CONTACTS_TYPEHASH,
                    owner,
                    pqRoot,
                    dataHash,
                    nonce,
                    deadline
                )
            );
    }

    function _toTypedDataHash(bytes32 structHash) private view returns (bytes32) {
        return
            keccak256(
                abi.encodePacked("\x19\x01", domainSeparatorEIP712(), structHash)
            );
    }

    function _buildDomainSeparator() private view returns (bytes32) {
        return
            keccak256(
                abi.encode(
                    _EIP712_DOMAIN_TYPEHASH,
                    _NAME_HASH,
                    _VERSION_HASH,
                    block.chainid,
                    address(this)
                )
            );
    }

    /// @dev ECDSA recovery with EIP-2 low-`s` and valid-`v` enforcement.
    function _recover(bytes32 digest, bytes calldata signature)
        private
        pure
        returns (address)
    {
        if (signature.length != 65) return address(0);
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := calldataload(signature.offset)
            s := calldataload(add(signature.offset, 32))
            v := byte(0, calldataload(add(signature.offset, 64)))
        }
        if (
            uint256(s) >
            0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0
        ) {
            return address(0);
        }
        if (v != 27 && v != 28) return address(0);
        return ecrecover(digest, v, r, s);
    }

    // ---------------------------------------------------------------------
    // Post-quantum (WOTS+ / Merkle) helpers
    // ---------------------------------------------------------------------

    /// @dev The WOTS message: domain-separated by contract, chain, op, owner,
    ///      data, leaf and deadline.
    function _pqMessage(
        bytes32 op,
        address owner,
        bytes32 dataHash,
        uint256 leaf,
        uint256 deadline
    ) private view returns (bytes32) {
        return
            keccak256(
                abi.encode(
                    _PQ_DOMAIN,
                    block.chainid,
                    address(this),
                    op,
                    owner,
                    dataHash,
                    leaf,
                    deadline
                )
            );
    }

    /// @dev Verify a Winternitz signature + Merkle path against `root`.
    function _verifyWots(
        bytes32 root,
        bytes32 message,
        uint256 leafIndex,
        bytes32[] calldata sig,
        bytes32[] calldata proof
    ) private pure returns (bool) {
        uint256[LEN] memory d = _digits(message);
        bytes32[] memory pk = new bytes32[](LEN);
        for (uint256 i = 0; i < LEN; i++) {
            pk[i] = _chain(i, sig[i], d[i], CHAIN_MAX - d[i]);
        }
        bytes32 leaf = keccak256(abi.encodePacked(pk));
        return _merkleRoot(leaf, leafIndex, proof) == root;
    }

    /// @dev LEN1 base-16 message digits + LEN2 checksum digits. Checksum =
    ///      Σ(W-1−d[i]); raising a digit lowers it, so forgery must invert a chain.
    function _digits(bytes32 message)
        private
        pure
        returns (uint256[LEN] memory d)
    {
        uint256 m = uint256(message);
        uint256 checksum;
        for (uint256 i = 0; i < LEN1; i++) {
            uint256 digit = (m >> (LOG_W * (LEN1 - 1 - i))) & (W - 1);
            d[i] = digit;
            checksum += CHAIN_MAX - digit;
        }
        for (uint256 j = 0; j < LEN2; j++) {
            d[LEN1 + j] = (checksum >> (LOG_W * (LEN2 - 1 - j))) & (W - 1);
        }
    }

    /// @dev Position-tweaked chain: `count` steps of keccak256(chainIndex,step,x).
    function _chain(
        uint256 chainIndex,
        bytes32 x,
        uint256 fromStep,
        uint256 count
    ) private pure returns (bytes32) {
        for (uint256 k = 0; k < count; k++) {
            x = keccak256(abi.encodePacked(chainIndex, fromStep + k, x));
        }
        return x;
    }

    /// @dev Fold `leaf` at `index` up its Merkle `proof`; index bits fix order.
    function _merkleRoot(bytes32 leaf, uint256 index, bytes32[] calldata proof)
        private
        pure
        returns (bytes32)
    {
        bytes32 h = leaf;
        for (uint256 i = 0; i < proof.length; i++) {
            if (index & 1 == 0) {
                h = keccak256(abi.encodePacked(h, proof[i]));
            } else {
                h = keccak256(abi.encodePacked(proof[i], h));
            }
            index >>= 1;
        }
        return h;
    }
}
