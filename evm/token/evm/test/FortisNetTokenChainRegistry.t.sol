// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Test} from "forge-std/Test.sol";
import {ChainTypes} from "../src/ChainTypes.sol";
import {FortisNetToken} from "../src/FortisNetToken.sol";
import {TokenConfig} from "./helpers/TokenConfig.sol";

using TokenConfig for FortisNetToken;

/// @dev Externalises the library so reverts and pure results can be asserted through a call.
contract ChainTypesHarness {
    function toEvmAddress(bytes32 party) external pure returns (address) {
        return ChainTypes.toEvmAddress(party);
    }

    function isValidParty(bytes32 party, uint8 chainType) external pure returns (bool) {
        return ChainTypes.isValidParty(party, chainType);
    }

    function taggedParty(bytes20 accountId, bool hasTag, uint32 tag) external pure returns (bytes32) {
        return ChainTypes.taggedParty(accountId, hasTag, tag);
    }

    function evmParty(address account) external pure returns (bytes32) {
        return ChainTypes.evmParty(account);
    }

    function isKnown(uint8 chainType) external pure returns (bool) {
        return ChainTypes.isKnown(chainType);
    }
}

contract RegistryBridgeMock {}

/// @dev The token's chain registry, the gates it puts on `mintForBridge` and `burnForBridge`, and
///      the `ChainTypes` party encoding every other component has to reproduce. The registry holds
///      facts only: a registration is permanent, and whether a route is open is the bridge's call.
contract FortisNetTokenChainRegistryTest is Test {
    FortisNetToken internal token;
    ChainTypesHarness internal types;
    address internal bridgeMinter;
    address internal bob = makeAddr("bob");

    uint128 internal constant UNIT = 1e6;
    uint64 internal constant BASE = 8453;
    /// Governance-assigned identifiers for chains without an EIP-155 ID live above 2**32.
    uint64 internal constant RAW32_CHAIN = 1 << 40;
    uint64 internal constant TAGGED20_CHAIN = (1 << 40) + 1;
    bytes32 internal constant TRANSFER_ID = keccak256("transfer");
    bytes32 internal constant BURN_REFERENCE = keccak256("burn");

    function setUp() public {
        token = new FortisNetToken(address(this), 0);
        types = new ChainTypesHarness();
        bridgeMinter = address(new RegistryBridgeMock());
        token.appointBridgeMinter(bridgeMinter);
    }

    // ------------------------------------------------------------------
    // REGISTRY
    // ------------------------------------------------------------------

    function testRegisterChainStoresTheTypeAndEmits() public {
        token.proposeChain(BASE, ChainTypes.EVM);
        vm.warp(block.timestamp + token.CONFIG_DELAY());
        vm.expectEmit(true, false, false, true, address(token));
        emit FortisNetToken.ChainRegistered(BASE, ChainTypes.EVM);
        token.activateChain(BASE);
        assertEq(token.getChainType(BASE), ChainTypes.EVM);

        token.registerChainAfterDelay(RAW32_CHAIN, ChainTypes.RAW32);
        token.registerChainAfterDelay(TAGGED20_CHAIN, ChainTypes.TAGGED20);
        assertEq(token.getChainType(RAW32_CHAIN), ChainTypes.RAW32);
        assertEq(token.getChainType(TAGGED20_CHAIN), ChainTypes.TAGGED20);
    }

    function testChainRegistrationWaitsTheFullDelayAndAnyoneCanActivate() public {
        uint48 readyAt = uint48(block.timestamp) + token.CONFIG_DELAY();
        vm.expectEmit(true, false, false, true, address(token));
        emit FortisNetToken.ChainProposed(BASE, ChainTypes.EVM, readyAt);
        token.proposeChain(BASE, ChainTypes.EVM);

        (uint8 pendingType, uint48 pendingReadyAt,) = token.getPendingChain(BASE);
        assertEq(pendingType, ChainTypes.EVM);
        assertEq(pendingReadyAt, readyAt);
        assertEq(token.getChainType(BASE), ChainTypes.UNREGISTERED, "a proposal is not a registration");

        vm.warp(readyAt - 1);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.ProposalNotReady.selector, readyAt));
        token.activateChain(BASE);

        vm.warp(readyAt);
        vm.prank(makeAddr("anyone"));
        token.activateChain(BASE);
        assertEq(token.getChainType(BASE), ChainTypes.EVM);
        (, pendingReadyAt,) = token.getPendingChain(BASE);
        assertEq(pendingReadyAt, 0);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.NoPendingChain.selector, BASE));
        token.activateChain(BASE);
    }

    function testAChainProposalCanBeCancelledInstantlyButNotDuplicated() public {
        token.proposeChain(BASE, ChainTypes.EVM);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.ChainAlreadyProposed.selector, BASE));
        token.proposeChain(BASE, ChainTypes.RAW32);

        vm.expectEmit(true, false, false, false, address(token));
        emit FortisNetToken.ChainProposalCancelled(BASE);
        token.cancelChainProposal(BASE);
        vm.warp(block.timestamp + token.CONFIG_DELAY());
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.NoPendingChain.selector, BASE));
        token.activateChain(BASE);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.NoPendingChain.selector, BASE));
        token.cancelChainProposal(BASE);

        // Cancelling frees the chain ID for a corrected proposal.
        token.registerChainAfterDelay(BASE, ChainTypes.RAW32);
        assertEq(token.getChainType(BASE), ChainTypes.RAW32);
    }

    function testUnregisteredChainReadsAsUntyped() public view {
        assertEq(token.getChainType(BASE), ChainTypes.UNREGISTERED);
    }

    function testRegisterChainRefusesZeroTheLocalChainUnknownTypesAndReRegistration() public {
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.InvalidChainId.selector, uint64(0)));
        token.proposeChain(0, ChainTypes.EVM);
        uint64 local = uint64(block.chainid);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.InvalidChainId.selector, local));
        token.proposeChain(local, ChainTypes.EVM);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.InvalidChainType.selector, ChainTypes.UNREGISTERED));
        token.proposeChain(BASE, ChainTypes.UNREGISTERED);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.InvalidChainType.selector, uint8(4)));
        token.proposeChain(BASE, 4);

        token.registerChainAfterDelay(BASE, ChainTypes.EVM);
        // A registration is permanent and its type immutable: a second registration under the same
        // ID is refused whatever the type, because every party already committed in a transfer
        // with that chain was validated under the first one. There is no way to remove an entry.
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.ChainAlreadyRegistered.selector, BASE));
        token.proposeChain(BASE, ChainTypes.RAW32);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.ChainAlreadyRegistered.selector, BASE));
        token.proposeChain(BASE, ChainTypes.EVM);
        assertEq(token.getChainType(BASE), ChainTypes.EVM);
    }

    // ------------------------------------------------------------------
    // MINT GATE
    // ------------------------------------------------------------------

    function testBridgeMintRequiresARegisteredSourceChain() public {
        vm.prank(bridgeMinter);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.ChainNotRegistered.selector, BASE));
        token.mintForBridge(TRANSFER_ID, BASE, BURN_REFERENCE, 0, bob, UNIT, 0);
        assertEq(token.totalSupply(), 0);
        assertEq(token.getBridgeMintRecords(TRANSFER_ID).sourceBurnReference, bytes32(0), "nothing recorded");

        // Nothing was recorded, so the same evidence mints once the chain is registered.
        token.registerChainAfterDelay(BASE, ChainTypes.EVM);
        vm.prank(bridgeMinter);
        vm.expectEmit(true, true, true, true, address(token));
        emit FortisNetToken.BridgeMint(TRANSFER_ID, BASE, BURN_REFERENCE, 0, bob, UNIT, UNIT);
        token.mintForBridge(TRANSFER_ID, BASE, BURN_REFERENCE, 0, bob, UNIT, 0);
        assertEq(token.balanceOf(bob), UNIT);
    }

    function testBridgeMintTreatsTheBurnReferenceAndIndexAsOpaquePerChain() public {
        // A chain whose transactions carry one burn reports index zero, one with several burns per
        // transaction reports the burn's position, and the reference is the transaction identifier
        // or its SHA-256 digest. The token folds both into the replay key and stores them; it
        // interprets neither.
        token.registerChainAfterDelay(RAW32_CHAIN, ChainTypes.RAW32);
        token.registerChainAfterDelay(TAGGED20_CHAIN, ChainTypes.TAGGED20);
        bytes32 digestReference = sha256("long-transaction-identifier");
        bytes32 hashReference = keccak256("transaction-hash");
        bytes32 hashBurnId = token.computeSourceBurnId(TAGGED20_CHAIN, hashReference, 0);

        vm.startPrank(bridgeMinter);
        token.mintForBridge(keccak256("from-raw32"), RAW32_CHAIN, digestReference, 3, bob, UNIT, 0);
        token.mintForBridge(keccak256("from-tagged20"), TAGGED20_CHAIN, hashReference, 0, bob, UNIT, 0);
        // The same reference under another chain is another burn; under the same chain a replay.
        token.mintForBridge(keccak256("from-raw32-2"), RAW32_CHAIN, hashReference, 0, bob, UNIT, 0);
        vm.expectRevert(
            abi.encodeWithSelector(
                FortisNetToken.SourceBurnAlreadyMinted.selector, hashBurnId, keccak256("from-tagged20")
            )
        );
        token.mintForBridge(keccak256("from-tagged20-2"), TAGGED20_CHAIN, hashReference, 0, bob, UNIT, 0);
        vm.stopPrank();

        assertEq(token.balanceOf(bob), 3 * UNIT);
        FortisNetToken.BridgeMintRecord memory record = token.getBridgeMintRecords(keccak256("from-raw32"));
        assertEq(record.sourceChainId, RAW32_CHAIN);
        assertEq(record.sourceBurnReference, digestReference);
        assertEq(record.sourceBurnIndex, 3);
    }

    // ------------------------------------------------------------------
    // BURN GATE
    // ------------------------------------------------------------------

    function testBridgeBurnRequiresARegisteredDestinationAndReportsIt() public {
        token.registerChainAfterDelay(BASE, ChainTypes.EVM);
        deal(address(token), bridgeMinter, 10 * UNIT, true);

        vm.prank(bridgeMinter);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.ChainNotRegistered.selector, RAW32_CHAIN));
        token.burnForBridge(TRANSFER_ID, RAW32_CHAIN, UNIT);
        assertEq(token.totalSupply(), 10 * UNIT);

        vm.prank(bridgeMinter);
        vm.expectEmit(true, true, true, true, address(token));
        emit FortisNetToken.BridgeBurn(TRANSFER_ID, bridgeMinter, BASE, UNIT);
        token.burnForBridge(TRANSFER_ID, BASE, UNIT);
        assertEq(token.totalSupply(), 9 * UNIT);
    }

    function testBridgeBurnRefusesAZeroDestinationChain() public {
        deal(address(token), bridgeMinter, UNIT, true);
        vm.prank(bridgeMinter);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.ChainNotRegistered.selector, uint64(0)));
        token.burnForBridge(TRANSFER_ID, 0, UNIT);
    }

    // ------------------------------------------------------------------
    // PARTY ENCODING
    // ------------------------------------------------------------------

    function testEvmPartyRoundTripsAndRejectsDirtyUpperBytes() public {
        bytes32 party = types.evmParty(bob);
        assertEq(uint256(party) >> 160, 0);
        assertEq(types.toEvmAddress(party), bob);
        assertTrue(types.isValidParty(party, ChainTypes.EVM));
        assertFalse(types.isValidParty(bytes32(0), ChainTypes.EVM));

        bytes32 dirty = party | bytes32(uint256(1) << 200);
        assertFalse(types.isValidParty(dirty, ChainTypes.EVM));
        vm.expectRevert(abi.encodeWithSelector(ChainTypes.InvalidEvmParty.selector, dirty));
        types.toEvmAddress(dirty);
        vm.expectRevert(abi.encodeWithSelector(ChainTypes.InvalidEvmParty.selector, bytes32(0)));
        types.toEvmAddress(bytes32(0));
    }

    function testRaw32PartyIsAnyNonZeroWord() public view {
        assertTrue(types.isValidParty(keccak256("pubkey"), ChainTypes.RAW32));
        assertTrue(types.isValidParty(bytes32(uint256(1) << 255), ChainTypes.RAW32));
        assertFalse(types.isValidParty(bytes32(0), ChainTypes.RAW32));
    }

    function testTagged20PartyLayoutWithAndWithoutADestinationTag() public view {
        bytes20 account = bytes20(uint160(0xABCDEF));
        bytes32 plain = types.taggedParty(account, false, 0);
        assertEq(plain, bytes32(uint256(uint160(account))));
        assertTrue(types.isValidParty(plain, ChainTypes.TAGGED20));

        bytes32 tagged = types.taggedParty(account, true, 0x01020304);
        // Byte 0 flags, bytes 1-4 the tag big-endian, bytes 5-11 zero, bytes 12-31 the account.
        assertEq(uint8(tagged[0]), ChainTypes.TAG_PRESENT);
        assertEq(uint8(tagged[1]), 0x01);
        assertEq(uint8(tagged[4]), 0x04);
        assertEq((uint256(tagged) >> 160) & ((1 << 56) - 1), 0);
        assertEq(uint160(uint256(tagged)), uint160(account));
        assertTrue(types.isValidParty(tagged, ChainTypes.TAGGED20));

        // A tag without the flag, an unknown flag, dirty reserved bytes and a zero account.
        assertFalse(types.isValidParty(plain | bytes32(uint256(1) << 216), ChainTypes.TAGGED20));
        assertFalse(types.isValidParty(plain | bytes32(uint256(2) << 248), ChainTypes.TAGGED20));
        assertFalse(types.isValidParty(plain | bytes32(uint256(1) << 160), ChainTypes.TAGGED20));
        assertFalse(types.isValidParty(bytes32(uint256(1) << 248), ChainTypes.TAGGED20));
        assertFalse(types.isValidParty(bytes32(0), ChainTypes.TAGGED20));
    }

    function testUnknownChainTypesValidateNothing() public view {
        assertFalse(types.isKnown(ChainTypes.UNREGISTERED));
        assertTrue(types.isKnown(ChainTypes.EVM));
        assertTrue(types.isKnown(ChainTypes.RAW32));
        assertTrue(types.isKnown(ChainTypes.TAGGED20));
        assertFalse(types.isKnown(4));
        assertFalse(types.isValidParty(keccak256("x"), ChainTypes.UNREGISTERED));
        assertFalse(types.isValidParty(keccak256("x"), 4));
    }
}
