// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {BridgeTestFixture} from "./helpers/BridgeTestFixture.sol";
import {InterledgerBridge as Bridge} from "../src/InterledgerBridge.sol";
import {ChainTypes} from "../src/ChainTypes.sol";
import {FortisNetToken} from "../src/FortisNetToken.sol";
import {TokenConfig} from "./helpers/TokenConfig.sol";

using TokenConfig for FortisNetToken;

/// @dev The version-1 party encoding and the token's chain registry as seen from the bridge:
///      pairing with a typed counterpart, locking toward RAW32 and TAGGED20 parties, and the
///      incoming-transfer checks on malformed parties.
contract InterledgerBridgeChainTypesTest is BridgeTestFixture {
    uint64 internal constant RAW32_CHAIN = 1 << 40;
    uint64 internal constant TAGGED20_CHAIN = (1 << 40) + 1;
    bytes32 internal constant REMOTE_PROGRAM = keccak256("remote-bridge-program");
    bytes32 internal constant REMOTE_MINT = keccak256("remote-mint");
    bytes32 internal constant REMOTE_RECIPIENT = keccak256("remote-recipient");
    bytes20 internal constant ISSUER_ACCOUNT = bytes20(uint160(0x1234));

    function _hashlock() private pure returns (bytes32) {
        return sha256(abi.encodePacked(SECRET));
    }

    function _deadlines() private view returns (uint64 refundAfter, uint64 burnBefore) {
        return (uint64(block.timestamp + 30 minutes), uint64(block.timestamp + 90 minutes));
    }

    /// Deploys a bridge on eth paired with a non-EVM chain that it first registers on `ethToken`.
    function _bridgeTo(uint64 chainId, uint8 chainType, bytes32 remoteBridge, bytes32 remoteToken)
        private
        returns (Bridge bridge)
    {
        vm.chainId(1);
        ethToken.registerChainAfterDelay(chainId, chainType);
        bridge = new Bridge(address(this), address(ethToken), chainId, _config(), bytes32(0), bytes32(0));
        bridge.setCounterpart(remoteBridge, remoteToken);
    }

    // ---------------------------------------------------------------
    // Pairing
    // ---------------------------------------------------------------

    function testSetCounterpartRequiresARegisteredChainAndWellFormedParties() public {
        vm.chainId(1);
        Bridge bridge = new Bridge(address(this), address(ethToken), RAW32_CHAIN, _config(), bytes32(0), bytes32(0));
        // Not registered on the token: the chain has no type, so no party can be valid for it.
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        bridge.setCounterpart(REMOTE_PROGRAM, REMOTE_MINT);

        ethToken.registerChainAfterDelay(RAW32_CHAIN, ChainTypes.RAW32);
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        bridge.setCounterpart(bytes32(0), REMOTE_MINT);
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        bridge.setCounterpart(REMOTE_PROGRAM, bytes32(0));

        vm.expectEmit(true, true, false, true, address(bridge));
        emit Bridge.CounterpartConfigured(REMOTE_PROGRAM, REMOTE_MINT, ChainTypes.RAW32);
        bridge.setCounterpart(REMOTE_PROGRAM, REMOTE_MINT);
        assertEq(bridge.counterpartBridge(), REMOTE_PROGRAM);
        assertEq(bridge.counterpartToken(), REMOTE_MINT);
        assertEq(bridge.counterpartChainType(), ChainTypes.RAW32);
    }

    function testSetCounterpartRefusesADirtyEvmParty() public {
        vm.chainId(1);
        Bridge bridge = new Bridge(address(this), address(ethToken), 8453, _config(), bytes32(0), bytes32(0));
        bytes32 dirty = _party(address(baseBridge)) | bytes32(uint256(1) << 160);
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        bridge.setCounterpart(dirty, _party(address(baseToken)));
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        bridge.setCounterpart(_party(address(baseBridge)), dirty);
        bridge.setCounterpart(_party(address(baseBridge)), _party(address(baseToken)));
        assertEq(bridge.counterpartChainType(), ChainTypes.EVM);
    }

    function testFixturePairingRecordsTheEvmType() public view {
        assertEq(ethBridge.counterpartChainType(), ChainTypes.EVM);
        assertEq(ethBridge.counterpartBridge(), _party(address(baseBridge)));
        assertEq(baseBridge.counterpartToken(), _party(address(ethToken)));
    }

    // ---------------------------------------------------------------
    // Locking toward non-EVM parties
    // ---------------------------------------------------------------

    function testLockTowardARaw32ChainCommitsToTheRawIdentifier() public {
        Bridge bridge = _bridgeTo(RAW32_CHAIN, ChainTypes.RAW32, REMOTE_PROGRAM, REMOTE_MINT);
        (uint64 refundAfter, uint64 burnBefore) = _deadlines();
        vm.startPrank(alice);
        ethToken.approve(address(bridge), 100 * UNIT);
        bytes32 id =
            bridge.lockForBridge(REMOTE_RECIPIENT, 100 * UNIT, 100 * UNIT, 0, _hashlock(), refundAfter, burnBefore);
        vm.stopPrank();

        Bridge.Transfer memory t = bridge.getTransfer(id);
        assertEq(t.sourceChainId, 1);
        assertEq(t.sourceBridge, _party(address(bridge)));
        assertEq(t.sourceToken, _party(address(ethToken)));
        assertEq(t.destinationChainId, RAW32_CHAIN);
        assertEq(t.destinationBridge, REMOTE_PROGRAM);
        assertEq(t.destinationToken, REMOTE_MINT);
        assertEq(t.depositor, _party(alice));
        assertEq(t.recipient, REMOTE_RECIPIENT);
        assertEq(bridge.computeTransferId(t), id);

        // A refund decodes the depositor back to its EVM address.
        vm.warp(refundAfter);
        vm.expectEmit(true, true, true, true, address(bridge));
        emit Bridge.TransferRefunded(id, alice, 100 * UNIT, false);
        bridge.refundDeposit(id);
        assertEq(ethToken.balanceOf(alice), 1000 * UNIT);
    }

    function testLockTowardARaw32ChainRefusesZeroAndCounterpartParties() public {
        Bridge bridge = _bridgeTo(RAW32_CHAIN, ChainTypes.RAW32, REMOTE_PROGRAM, REMOTE_MINT);
        (uint64 refundAfter, uint64 burnBefore) = _deadlines();
        bytes32 hashlock = _hashlock();
        vm.startPrank(alice);
        ethToken.approve(address(bridge), 100 * UNIT);
        vm.expectRevert(Bridge.InvalidParty.selector);
        bridge.lockForBridge(bytes32(0), UNIT, 0, 0, hashlock, refundAfter, burnBefore);
        vm.expectRevert(Bridge.InvalidParty.selector);
        bridge.lockForBridge(REMOTE_PROGRAM, UNIT, 0, 0, hashlock, refundAfter, burnBefore);
        vm.expectRevert(Bridge.InvalidParty.selector);
        bridge.lockForBridge(REMOTE_MINT, UNIT, 0, 0, hashlock, refundAfter, burnBefore);
        vm.stopPrank();
        assertEq(bridge.nonce(), 0);
        assertEq(ethToken.balanceOf(alice), 1000 * UNIT);
    }

    function testLockTowardATagged20ChainValidatesTheTagLayout() public {
        bytes32 issuer = ChainTypes.taggedParty(ISSUER_ACCOUNT, false, 0);
        // One account both issues the token and operates the bridge, as an issuer account does.
        Bridge bridge = _bridgeTo(TAGGED20_CHAIN, ChainTypes.TAGGED20, issuer, issuer);
        (uint64 refundAfter, uint64 burnBefore) = _deadlines();
        bytes32 hashlock = _hashlock();
        bytes20 account = bytes20(uint160(0xBEEF));
        bytes32 tagged = ChainTypes.taggedParty(account, true, 42);
        bytes32 untagged = ChainTypes.taggedParty(account, false, 0);

        vm.startPrank(alice);
        ethToken.approve(address(bridge), 100 * UNIT);
        // A tag without the flag, an unknown flag and dirty reserved bytes are all refused.
        vm.expectRevert(Bridge.InvalidParty.selector);
        bridge.lockForBridge(untagged | bytes32(uint256(42) << 216), UNIT, 0, 0, hashlock, refundAfter, burnBefore);
        vm.expectRevert(Bridge.InvalidParty.selector);
        bridge.lockForBridge(untagged | bytes32(uint256(2) << 248), UNIT, 0, 0, hashlock, refundAfter, burnBefore);
        vm.expectRevert(Bridge.InvalidParty.selector);
        bridge.lockForBridge(untagged | bytes32(uint256(1) << 170), UNIT, 0, 0, hashlock, refundAfter, burnBefore);
        // The issuer is the counterpart and never a recipient.
        vm.expectRevert(Bridge.InvalidParty.selector);
        bridge.lockForBridge(issuer, UNIT, 0, 0, hashlock, refundAfter, burnBefore);

        bytes32 first = bridge.lockForBridge(tagged, UNIT, UNIT, 0, hashlock, refundAfter, burnBefore);
        bytes32 second = bridge.lockForBridge(untagged, UNIT, UNIT, 0, hashlock, refundAfter, burnBefore);
        vm.stopPrank();
        assertEq(bridge.getTransfer(first).recipient, tagged);
        assertEq(bridge.getTransfer(second).recipient, untagged);
        assertEq(bridge.totalLocked(), 2 * UNIT);
    }

    // ---------------------------------------------------------------
    // Incoming transfers with malformed parties
    // ---------------------------------------------------------------

    function testIncomingTransferRefusesMalformedRecipientAndDepositorParties() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        vm.chainId(8453);
        Bridge.Receipt memory r = _receipt(1);
        bytes32 receiptHash = keccak256(abi.encode(r));

        // Memory structs alias, so every variant is re-read from the bridge rather than copied.
        // The recipient is minted to on this chain, so it must be a clean EVM party.
        Bridge.Transfer memory bad = ethBridge.getTransfer(id);
        bad.recipient = t.recipient | bytes32(uint256(1) << 160);
        Bridge.Certificate memory c =
            _cert(baseBridge, baseBridge.LOCK_FINALIZED(), baseBridge.computeTransferId(bad), receiptHash);
        vm.expectRevert(Bridge.InvalidTransfer.selector);
        baseBridge.registerTransfer(bad, r, c);

        // The depositor lives on the counterpart and is checked against that chain's type.
        bad = ethBridge.getTransfer(id);
        bad.depositor = bytes32(0);
        c = _cert(baseBridge, baseBridge.LOCK_FINALIZED(), baseBridge.computeTransferId(bad), receiptHash);
        vm.expectRevert(Bridge.InvalidTransfer.selector);
        baseBridge.registerTransfer(bad, r, c);

        bad = ethBridge.getTransfer(id);
        bad.depositor = t.depositor | bytes32(uint256(1) << 200);
        c = _cert(baseBridge, baseBridge.LOCK_FINALIZED(), baseBridge.computeTransferId(bad), receiptHash);
        vm.expectRevert(Bridge.InvalidTransfer.selector);
        baseBridge.registerTransfer(bad, r, c);

        // The well-formed original still registers.
        _register(baseBridge, t);
        assertEq(uint256(baseBridge.getRegistry(id).status), uint256(Bridge.RegistryStatus.AwaitingBurn));
    }
}
