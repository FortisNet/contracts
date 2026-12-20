// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {WalletRegistry} from "../src/WalletRegistry.sol";

/// Exercises the hybrid (ECDSA + WOTS+/Merkle) WalletRegistry in its
/// registration-free (Option B) form: the account is `keccak256(owner, pqRoot)`
/// and every write carries both signatures. The test implements both signers.
contract WalletRegistryTest is Test {
    WalletRegistry internal reg;

    // ── WOTS parameters (mirror the contract) ──
    uint256 internal constant W = 16;
    uint256 internal constant LOG_W = 4;
    uint256 internal constant CHAIN_MAX = 15;
    uint256 internal constant LEN1 = 64;
    uint256 internal constant LEN2 = 3;
    uint256 internal constant LEN = 67;
    uint256 internal constant DEPTH = 3;
    uint256 internal constant N_LEAVES = 8;

    uint256 internal constant SECP256K1_N =
        0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    bytes32 internal constant DOMAIN_TYPEHASH =
        keccak256(
            "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"
        );
    bytes32 internal constant CLEAR_TYPEHASH =
        keccak256(
            "Clear(address owner,bytes32 pqRoot,uint256 nonce,uint256 deadline)"
        );

    uint256 internal ownerPk = 0xA11CE;
    address internal owner;
    address internal relayer = address(0xBEEF);
    bytes32 internal seed = keccak256("owner-wots-seed");
    bytes32 internal root; // WOTS/Merkle root derived from `seed`

    event WalletUpdated(address indexed owner, bytes32 indexed accountId, uint256 nonce);
    event ContactsUpdated(address indexed owner, bytes32 indexed accountId, uint256 nonce);
    event Cleared(address indexed owner, bytes32 indexed accountId, uint256 nonce);

    function setUp() public {
        reg = new WalletRegistry();
        owner = vm.addr(ownerPk);
        root = _root();
    }

    function _dl() internal view returns (uint256) {
        return block.timestamp + 5 minutes;
    }

    // ------------------------------------------------------------------
    // Classical (ECDSA / EIP-712) signer
    // ------------------------------------------------------------------

    function _domainSeparator() internal view returns (bytes32) {
        return
            keccak256(
                abi.encode(
                    DOMAIN_TYPEHASH,
                    keccak256(bytes("FortisWalletRegistry")),
                    keccak256(bytes("3")),
                    block.chainid,
                    address(reg)
                )
            );
    }

    function _typedDigest(bytes32 structHash) internal view returns (bytes32) {
        return
            keccak256(
                abi.encodePacked("\x19\x01", _domainSeparator(), structHash)
            );
    }

    function _sign(uint256 pk, bytes32 digest)
        internal
        pure
        returns (bytes memory)
    {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    // ------------------------------------------------------------------
    // Post-quantum (WOTS+ / Merkle) signer
    // ------------------------------------------------------------------

    function _sk(uint256 leaf, uint256 i) internal view returns (bytes32) {
        return keccak256(abi.encode(seed, leaf, i));
    }

    function _chain(uint256 chainIndex, bytes32 x, uint256 fromStep, uint256 count)
        internal
        pure
        returns (bytes32)
    {
        for (uint256 k = 0; k < count; k++) {
            x = keccak256(abi.encodePacked(chainIndex, fromStep + k, x));
        }
        return x;
    }

    function _leafPk(uint256 leaf) internal view returns (bytes32) {
        bytes32[] memory pk = new bytes32[](LEN);
        for (uint256 i = 0; i < LEN; i++) {
            pk[i] = _chain(i, _sk(leaf, i), 0, CHAIN_MAX);
        }
        return keccak256(abi.encodePacked(pk));
    }

    function _leaves() internal view returns (bytes32[] memory leaves) {
        leaves = new bytes32[](N_LEAVES);
        for (uint256 i = 0; i < N_LEAVES; i++) {
            leaves[i] = _leafPk(i);
        }
    }

    function _root() internal view returns (bytes32) {
        bytes32[] memory nodes = _leaves();
        uint256 n = N_LEAVES;
        while (n > 1) {
            for (uint256 j = 0; j < n / 2; j++) {
                nodes[j] = keccak256(
                    abi.encodePacked(nodes[2 * j], nodes[2 * j + 1])
                );
            }
            n /= 2;
        }
        return nodes[0];
    }

    function _proof(uint256 index) internal view returns (bytes32[] memory proof) {
        bytes32[] memory nodes = _leaves();
        proof = new bytes32[](DEPTH);
        uint256 n = N_LEAVES;
        uint256 idx = index;
        uint256 level = 0;
        while (n > 1) {
            proof[level] = nodes[idx ^ 1];
            for (uint256 j = 0; j < n / 2; j++) {
                nodes[j] = keccak256(
                    abi.encodePacked(nodes[2 * j], nodes[2 * j + 1])
                );
            }
            idx >>= 1;
            n >>= 1;
            level++;
        }
    }

    function _digits(bytes32 message)
        internal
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

    function _wotsSign(uint256 leaf, bytes32 message)
        internal
        view
        returns (bytes32[] memory sig)
    {
        uint256[LEN] memory d = _digits(message);
        sig = new bytes32[](LEN);
        for (uint256 i = 0; i < LEN; i++) {
            sig[i] = _chain(i, _sk(leaf, i), 0, d[i]);
        }
    }

    // ------------------------------------------------------------------
    // High-level flows
    // ------------------------------------------------------------------

    function _doSetWallet(bytes memory data) internal {
        uint256 dl = _dl();
        uint256 leaf = reg.getLeaf(owner, root);
        bytes memory ecdsaSig = _sign(
            ownerPk,
            reg.hashUpdateWalletEIP712(owner, root, data, reg.getNonce(owner, root), dl)
        );
        bytes32[] memory wsig = _wotsSign(leaf, reg.walletPqMessage(owner, data, leaf, dl));
        reg.setWallet(
            owner, root, data, WalletRegistry.PqAuth(dl, ecdsaSig, wsig, _proof(leaf))
        );
    }

    function _doSetContacts(bytes memory data) internal {
        uint256 dl = _dl();
        uint256 leaf = reg.getLeaf(owner, root);
        bytes memory ecdsaSig = _sign(
            ownerPk,
            reg.hashUpdateContactsEIP712(owner, root, data, reg.getNonce(owner, root), dl)
        );
        bytes32[] memory wsig = _wotsSign(leaf, reg.contactsPqMessage(owner, data, leaf, dl));
        reg.setContacts(
            owner, root, data, WalletRegistry.PqAuth(dl, ecdsaSig, wsig, _proof(leaf))
        );
    }

    // ------------------------------------------------------------------
    // Happy paths (no registration; both signatures)
    // ------------------------------------------------------------------

    function test_SetWallet_HybridHappyPath() public {
        bytes memory data = hex"deadbeef";
        bytes32 id = reg.accountId(owner, root);

        vm.expectEmit(true, true, false, true);
        emit WalletUpdated(owner, id, 0);

        vm.warp(1_700_000_000);
        _doSetWallet(data);

        assertEq(reg.getWallets(owner, root), data);
        assertEq(reg.getNonce(owner, root), 1);
        assertEq(reg.getLeaf(owner, root), 1);
        assertEq(reg.getWalletUpdatedAt(owner, root), 1_700_000_000);
        assertEq(reg.getWalletCount(), 1);
    }

    function test_MaxWalletBackupFitsReviewedGasLimit() public {
        bytes memory data = new bytes(512);
        for (uint256 i = 0; i < data.length; ++i) data[i] = 0xff;
        bytes32 singleLeafRoot = _leafPk(0);
        uint256 deadline = _dl();
        bytes memory sig = _sign(
            ownerPk, reg.hashUpdateWalletEIP712(owner, singleLeafRoot, data, 0, deadline)
        );
        bytes32[] memory wots = _wotsSign(0, reg.walletPqMessage(owner, data, 0, deadline));
        // Keep 75,000 gas of the client's 1,000,000 limit for transaction
        // intrinsic gas, including the complete calldata at its upper cost.
        reg.setWallet{gas: 925000}(
            owner,
            singleLeafRoot,
            data,
            WalletRegistry.PqAuth(deadline, sig, wots, new bytes32[](0))
        );
        assertEq(reg.getWallets(owner, singleLeafRoot), data);
        assertEq(reg.getLeaf(owner, singleLeafRoot), 1);
    }

    function test_SequentialWritesAdvanceBothCounters() public {
        _doSetWallet(hex"1111"); // nonce 0, leaf 0
        _doSetContacts(hex"2222"); // nonce 1, leaf 1
        _doSetWallet(hex"3333"); // nonce 2, leaf 2

        assertEq(reg.getWallets(owner, root), hex"3333");
        assertEq(reg.getContacts(owner, root), hex"2222");
        assertEq(reg.getNonce(owner, root), 3);
        assertEq(reg.getLeaf(owner, root), 3);
        assertEq(reg.getWalletCount(), 1);
        assertEq(reg.getContactsCount(), 1);
    }

    function test_Clear_ClearsBoth() public {
        _doSetWallet(hex"1234");
        _doSetContacts(hex"5678");
        assertEq(reg.getWalletCount(), 1);
        assertEq(reg.getContactsCount(), 1);

        uint256 dl = _dl();
        uint256 leaf = reg.getLeaf(owner, root);
        bytes memory ecdsaSig = _sign(
            ownerPk,
            _typedDigest(
                keccak256(abi.encode(CLEAR_TYPEHASH, owner, root, reg.getNonce(owner, root), dl))
            )
        );
        bytes32[] memory wsig = _wotsSign(leaf, reg.clearPqMessage(owner, leaf, dl));

        vm.prank(relayer);
        reg.clear(owner, root, WalletRegistry.PqAuth(dl, ecdsaSig, wsig, _proof(leaf)));

        assertEq(reg.getWallets(owner, root), hex"");
        assertEq(reg.getContacts(owner, root), hex"");
        assertEq(reg.getWalletCount(), 0);
        assertEq(reg.getContactsCount(), 0);
        assertEq(reg.getWalletUpdatedAt(owner, root), 0);
        assertEq(reg.getContactsUpdatedAt(owner, root), 0);
    }

    function test_EmptyOverwriteDecrementsCounts() public {
        _doSetWallet(hex"01");
        assertEq(reg.getWalletCount(), 1);
        _doSetWallet(hex"");
        assertEq(reg.getWalletCount(), 0);

        _doSetContacts(hex"02");
        assertEq(reg.getContactsCount(), 1);
        _doSetContacts(hex"");
        assertEq(reg.getContactsCount(), 0);
    }

    // ------------------------------------------------------------------
    // Post-quantum half failures (ECDSA valid)
    // ------------------------------------------------------------------

    function test_ZeroRoot_Reverts() public {
        // Valid ECDSA for pqRoot 0, but the PQ half rejects a zero root.
        bytes memory data = hex"deadbeef";
        uint256 dl = _dl();
        bytes memory ecdsaSig = _sign(
            ownerPk,
            reg.hashUpdateWalletEIP712(owner, bytes32(0), data, 0, dl)
        );
        bytes32[] memory wsig = new bytes32[](LEN);
        bytes32[] memory proof = new bytes32[](DEPTH);

        vm.expectRevert(WalletRegistry.InvalidRoot.selector);
        reg.setWallet(owner, bytes32(0), data, WalletRegistry.PqAuth(dl, ecdsaSig, wsig, proof));
    }

    function test_ForgedWots_Reverts() public {
        bytes memory data = hex"deadbeef";
        uint256 dl = _dl();
        uint256 leaf = reg.getLeaf(owner, root);
        bytes memory ecdsaSig = _sign(
            ownerPk,
            reg.hashUpdateWalletEIP712(owner, root, data, reg.getNonce(owner, root), dl)
        );
        bytes32[] memory wsig = _wotsSign(leaf, reg.walletPqMessage(owner, data, leaf, dl));
        wsig[5] = keccak256("forged");
        bytes32[] memory proof = _proof(leaf);

        vm.expectRevert(WalletRegistry.InvalidPqSignature.selector);
        reg.setWallet(owner, root, data, WalletRegistry.PqAuth(dl, ecdsaSig, wsig, proof));
    }

    function test_WrongMerkleProof_Reverts() public {
        bytes memory data = hex"deadbeef";
        uint256 dl = _dl();
        uint256 leaf = reg.getLeaf(owner, root);
        bytes memory ecdsaSig = _sign(
            ownerPk,
            reg.hashUpdateWalletEIP712(owner, root, data, reg.getNonce(owner, root), dl)
        );
        bytes32[] memory wsig = _wotsSign(leaf, reg.walletPqMessage(owner, data, leaf, dl));
        bytes32[] memory proof = _proof(leaf);
        proof[0] = keccak256("wrong");

        vm.expectRevert(WalletRegistry.InvalidPqSignature.selector);
        reg.setWallet(owner, root, data, WalletRegistry.PqAuth(dl, ecdsaSig, wsig, proof));
    }

    function test_BadWotsLength_Reverts() public {
        bytes memory data = hex"deadbeef";
        uint256 dl = _dl();
        bytes memory ecdsaSig = _sign(
            ownerPk,
            reg.hashUpdateWalletEIP712(owner, root, data, reg.getNonce(owner, root), dl)
        );
        bytes32[] memory shortSig = new bytes32[](LEN - 1);
        bytes32[] memory proof = _proof(0);

        vm.expectRevert(WalletRegistry.BadSignatureLength.selector);
        reg.setWallet(owner, root, data, WalletRegistry.PqAuth(dl, ecdsaSig, shortSig, proof));
    }

    // ------------------------------------------------------------------
    // Classical half failures (checked first)
    // ------------------------------------------------------------------

    function test_WrongEcdsaSigner_Reverts() public {
        bytes memory data = hex"deadbeef";
        uint256 dl = _dl();
        uint256 leaf = reg.getLeaf(owner, root);
        bytes memory badEcdsa = _sign(
            0xBAD,
            reg.hashUpdateWalletEIP712(owner, root, data, reg.getNonce(owner, root), dl)
        );
        bytes32[] memory wsig = _wotsSign(leaf, reg.walletPqMessage(owner, data, leaf, dl));
        bytes32[] memory proof = _proof(leaf);

        vm.expectRevert(WalletRegistry.InvalidSignature.selector);
        reg.setWallet(owner, root, data, WalletRegistry.PqAuth(dl, badEcdsa, wsig, proof));
    }

    function test_ZeroOwner_Reverts() public {
        bytes32[] memory wsig = new bytes32[](LEN);
        bytes32[] memory proof = new bytes32[](DEPTH);
        vm.expectRevert(WalletRegistry.ZeroOwner.selector);
        reg.setWallet(
            address(0),
            root,
            hex"01",
            WalletRegistry.PqAuth(_dl(), _sign(ownerPk, bytes32(uint256(1))), wsig, proof)
        );
    }

    function test_Expired_Reverts() public {
        vm.warp(1_000_000);
        bytes memory data = hex"deadbeef";
        uint256 past = block.timestamp - 1;
        bytes memory ecdsaSig = _sign(
            ownerPk,
            reg.hashUpdateWalletEIP712(owner, root, data, 0, past)
        );
        bytes32[] memory wsig = _wotsSign(0, reg.walletPqMessage(owner, data, 0, past));
        bytes32[] memory proof = _proof(0);

        vm.expectRevert(WalletRegistry.SignatureExpired.selector);
        reg.setWallet(owner, root, data, WalletRegistry.PqAuth(past, ecdsaSig, wsig, proof));
    }

    function test_DeadlineTooFar_Reverts() public {
        vm.warp(1_000_000);
        bytes memory data = hex"deadbeef";
        uint256 tooFar = block.timestamp + 6 minutes;
        bytes memory ecdsaSig = _sign(
            ownerPk,
            reg.hashUpdateWalletEIP712(owner, root, data, 0, tooFar)
        );
        bytes32[] memory wsig = _wotsSign(0, reg.walletPqMessage(owner, data, 0, tooFar));
        bytes32[] memory proof = _proof(0);

        vm.expectRevert(WalletRegistry.DeadlineTooFar.selector);
        reg.setWallet(owner, root, data, WalletRegistry.PqAuth(tooFar, ecdsaSig, wsig, proof));
    }

    function test_TamperedData_Reverts() public {
        bytes memory data = hex"deadbeef";
        uint256 dl = _dl();
        uint256 leaf = reg.getLeaf(owner, root);
        bytes memory ecdsaSig = _sign(
            ownerPk,
            reg.hashUpdateWalletEIP712(owner, root, data, reg.getNonce(owner, root), dl)
        );
        bytes32[] memory wsig = _wotsSign(leaf, reg.walletPqMessage(owner, data, leaf, dl));
        bytes32[] memory proof = _proof(leaf);

        // Submit different data with signatures for `data`.
        vm.expectRevert(WalletRegistry.InvalidSignature.selector);
        reg.setWallet(owner, root, hex"deadbeff", WalletRegistry.PqAuth(dl, ecdsaSig, wsig, proof));
    }

    // ── ECDSA signature-encoding checks (ECDSA half is verified first) ──

    function _ecdsaEdge(bytes memory badEcdsa) internal {
        bytes memory data = hex"deadbeef";
        uint256 dl = _dl();
        bytes32[] memory wsig = new bytes32[](LEN);
        bytes32[] memory proof = new bytes32[](DEPTH);
        vm.expectRevert(WalletRegistry.InvalidSignature.selector);
        reg.setWallet(owner, root, data, WalletRegistry.PqAuth(dl, badEcdsa, wsig, proof));
    }

    function test_EcdsaBadLength_Reverts() public {
        (, bytes32 r, bytes32 s) = vm.sign(
            ownerPk,
            reg.hashUpdateWalletEIP712(owner, root, hex"deadbeef", 0, _dl())
        );
        _ecdsaEdge(abi.encodePacked(r, s)); // 64 bytes
    }

    function test_EcdsaHighS_Reverts() public {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(
            ownerPk,
            reg.hashUpdateWalletEIP712(owner, root, hex"deadbeef", 0, _dl())
        );
        _ecdsaEdge(
            abi.encodePacked(r, bytes32(SECP256K1_N - uint256(s)), v == 27 ? uint8(28) : uint8(27))
        );
    }

    function test_EcdsaBadV_Reverts() public {
        (, bytes32 r, bytes32 s) = vm.sign(
            ownerPk,
            reg.hashUpdateWalletEIP712(owner, root, hex"deadbeef", 0, _dl())
        );
        _ecdsaEdge(abi.encodePacked(r, s, uint8(29)));
    }

    // ------------------------------------------------------------------
    // Domain separator & fuzz
    // ------------------------------------------------------------------

    function test_DomainSeparator_RebuildsOnChainIdChange() public {
        bytes32 dsBefore = reg.domainSeparatorEIP712();
        vm.chainId(block.chainid + 1);
        bytes32 dsAfter = reg.domainSeparatorEIP712();
        assertTrue(dsBefore != dsAfter);
        assertEq(dsAfter, _domainSeparator());
    }

    function testFuzz_SetWallet_RoundTrips(bytes memory data) public {
        _doSetWallet(data);
        assertEq(reg.getWallets(owner, root), data);
        assertEq(reg.getLeaf(owner, root), 1);
    }
}
