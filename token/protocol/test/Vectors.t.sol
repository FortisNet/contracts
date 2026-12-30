// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Test} from "forge-std/Test.sol";
import {FortisNetToken} from "xfn-evm/FortisNetToken.sol";
import {InterledgerBridge} from "xfn-evm/InterledgerBridge.sol";

/// @dev `vectors.json` is what the Stellar, Cardano and XRPL implementations are tested against. This test
///      recomputes every value with the deployed-as-is EVM bridge, so all chains agree byte for byte.
///      Regenerate with `WRITE_VECTORS=true forge test`.
contract VectorsTest is Test {
    uint256 private constant ETHEREUM = 1;
    // Governance-assigned IDs: 2**32 plus the chain's SLIP-44 coin type.
    uint256 private constant XRPL = (1 << 32) + 144;
    uint256 private constant STELLAR = (1 << 32) + 148;
    uint256 private constant CARDANO = (1 << 32) + 1815;

    bytes32 private constant EVM_ACCOUNT = bytes32(uint256(uint160(0x1111111111111111111111111111111111111111)));
    bytes32 private constant RAW_ACCOUNT = keccak256("raw32 account");
    // Account 0x33..33 with destination tag 7.
    bytes32 private constant TAGGED_ACCOUNT =
        bytes32((uint256(1) << 248) | (uint256(7) << 216) | uint160(0x3333333333333333333333333333333333333333));

    InterledgerBridge private bridge;
    string private json;

    function setUp() public {
        vm.chainId(ETHEREUM);
        FortisNetToken token = new FortisNetToken(address(this), 0);
        InterledgerBridge.ValidatorConfig memory config;
        config.groupA = new address[](1);
        config.groupB = new address[](1);
        (config.groupA[0], config.groupB[0], config.quorumA, config.quorumB) = (address(0xA1), address(0xB1), 1, 1);
        bridge = new InterledgerBridge(address(this), address(token), STELLAR, config, bytes32(0), bytes32(0));
    }

    function testVectorsMatchTheEvmBridge() public {
        _transfer("ethereum_to_stellar", ETHEREUM, STELLAR, EVM_ACCOUNT, RAW_ACCOUNT);
        _transfer("stellar_to_ethereum", STELLAR, ETHEREUM, RAW_ACCOUNT, EVM_ACCOUNT);
        _transfer("ethereum_to_cardano", ETHEREUM, CARDANO, EVM_ACCOUNT, RAW_ACCOUNT);
        _transfer("cardano_to_ethereum", CARDANO, ETHEREUM, RAW_ACCOUNT, EVM_ACCOUNT);
        _transfer("ethereum_to_xrpl", ETHEREUM, XRPL, EVM_ACCOUNT, TAGGED_ACCOUNT);
        _transfer("xrpl_to_ethereum", XRPL, ETHEREUM, TAGGED_ACCOUNT, EVM_ACCOUNT);
        // Nonces as large as these chains really make them: an account ID with a counter, and a hash.
        _transfer("xrpl_to_stellar", XRPL, STELLAR, TAGGED_ACCOUNT, RAW_ACCOUNT, (uint256(type(uint160).max) << 32) | 7);
        _transfer("cardano_to_stellar", CARDANO, STELLAR, RAW_ACCOUNT, RAW_ACCOUNT, type(uint256).max - 41);

        InterledgerBridge.Receipt memory receipt =
            InterledgerBridge.Receipt(keccak256("transaction"), 3, 123_456, keccak256("block"));
        bytes32 receiptHash = keccak256(abi.encode(receipt));
        bytes32 evidenceHash = keccak256(abi.encode(InterledgerBridge.BurnEvidence(receipt, 99_000_000)));
        vm.serializeBytes32("receipt", "transactionReference", receipt.transactionReference);
        vm.serializeUint("receipt", "index", receipt.index);
        vm.serializeUint("receipt", "blockNumber", receipt.blockNumber);
        vm.serializeBytes32("receipt", "blockHash", receipt.blockHash);
        vm.serializeBytes32("receipt", "receiptHash", receiptHash);
        vm.serializeUint("receipt", "supplyAfterBurn", 99_000_000);
        vm.serializeString("root", "receipt", vm.serializeBytes32("receipt", "burnEvidenceHash", evidenceHash));

        // The same attestation under both EIP-712 domains.
        bytes32 id = keccak256("transfer");
        bytes32 stage = bridge.BURN_FINALIZED();
        bytes32 salt = keccak256("bridge party");
        bytes32 structHash = keccak256(
            abi.encode(bridge.ATTESTATION_TYPEHASH(), stage, id, evidenceHash, uint256(2), uint64(1_900_000_000))
        );
        assertEq(
            bridge.attestationDigest(stage, id, evidenceHash, 2, 1_900_000_000),
            keccak256(abi.encodePacked(hex"1901", _evmDomain(address(bridge)), structHash))
        );
        vm.serializeBytes32("attestation", "stage", stage);
        vm.serializeBytes32("attestation", "transferId", id);
        vm.serializeUint("attestation", "epoch", 2);
        vm.serializeUint("attestation", "validUntil", 1_900_000_000);
        vm.serializeAddress("attestation", "evmBridge", address(bridge));
        vm.serializeBytes32(
            "attestation", "evmDigest", bridge.attestationDigest(stage, id, evidenceHash, 2, 1_900_000_000)
        );
        vm.serializeUint("attestation", "saltChainId", STELLAR);
        vm.serializeBytes32("attestation", "salt", salt);
        json = vm.serializeString(
            "root",
            "attestation",
            vm.serializeBytes32(
                "attestation",
                "saltDigest",
                keccak256(abi.encodePacked(hex"1901", _saltDomain(STELLAR, salt), structHash))
            )
        );

        if (vm.envOr("WRITE_VECTORS", false)) vm.writeJson(json, "vectors.json");
        assertEq(
            keccak256(abi.encode(vm.parseJson(json))), keccak256(abi.encode(vm.parseJson(vm.readFile("vectors.json"))))
        );
    }

    function _transfer(string memory name, uint256 from, uint256 to, bytes32 depositor, bytes32 recipient) private {
        _transfer(name, from, to, depositor, recipient, 42);
    }

    function _transfer(
        string memory name,
        uint256 from,
        uint256 to,
        bytes32 depositor,
        bytes32 recipient,
        uint256 nonce
    ) private {
        InterledgerBridge.Transfer memory t = InterledgerBridge.Transfer({
            sourceChainId: from,
            sourceBridge: keccak256("source bridge"),
            sourceToken: keccak256("source token"),
            destinationChainId: to,
            destinationBridge: keccak256("destination bridge"),
            destinationToken: keccak256("destination token"),
            nonce: nonce,
            depositor: depositor,
            recipient: recipient,
            amount: 1_234_567_890,
            minimumRecipientAmount: 1_200_000_000,
            hashlock: sha256(abi.encodePacked(keccak256("preimage"))),
            refundAfter: 1_800_000_000,
            burnBefore: 1_800_003_600
        });
        vm.serializeUint(name, "sourceChainId", t.sourceChainId);
        vm.serializeBytes32(name, "sourceBridge", t.sourceBridge);
        vm.serializeBytes32(name, "sourceToken", t.sourceToken);
        vm.serializeUint(name, "destinationChainId", t.destinationChainId);
        vm.serializeBytes32(name, "destinationBridge", t.destinationBridge);
        vm.serializeBytes32(name, "destinationToken", t.destinationToken);
        // JSON readers lose digits of numbers beyond 2**53.
        if (nonce < 2 ** 53) vm.serializeUint(name, "nonce", nonce);
        else vm.serializeBytes32(name, "nonce", bytes32(nonce));
        vm.serializeBytes32(name, "depositor", t.depositor);
        vm.serializeBytes32(name, "recipient", t.recipient);
        vm.serializeUint(name, "amount", t.amount);
        vm.serializeUint(name, "minimumRecipientAmount", t.minimumRecipientAmount);
        vm.serializeBytes32(name, "hashlock", t.hashlock);
        vm.serializeUint(name, "refundAfter", t.refundAfter);
        vm.serializeUint(name, "burnBefore", t.burnBefore);
        vm.serializeString("root", name, vm.serializeBytes32(name, "transferId", bridge.computeTransferId(t)));
    }

    function _evmDomain(address verifier) private view returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("FortisNet Interledger Bridge"),
                keccak256("1"),
                block.chainid,
                verifier
            )
        );
    }

    /// @dev A bridge that has no 20-byte address is named by the EIP-712 `salt` field instead: its 32-byte party.
    function _saltDomain(uint256 chainId, bytes32 party) private pure returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,bytes32 salt)"),
                keccak256("FortisNet Interledger Bridge"),
                keccak256("1"),
                chainId,
                party
            )
        );
    }
}
