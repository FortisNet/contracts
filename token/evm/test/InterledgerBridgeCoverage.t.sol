// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {BridgeTestFixture} from "./helpers/BridgeTestFixture.sol";
import {InterledgerBridge as Bridge} from "../src/InterledgerBridge.sol";
import {FortisNetToken} from "../src/FortisNetToken.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";

/// @dev Covers the validation branches the lifecycle suite never reaches: constructor rejections,
///      the wrong-chain guard, the `lockForBridge` argument checks, and the two entry points that
///      refuse to run before `setCounterpart`.
contract InterledgerBridgeCoverageTest is BridgeTestFixture {
    /// A bridge deployed but deliberately left unpaired.
    function _unpairedBridge() private returns (Bridge) {
        vm.chainId(1);
        return new Bridge(address(this), address(ethToken), 8453, _config(), bytes32(0), bytes32(0));
    }

    // ---------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------

    function testConstructorRejectsATokenWithoutCode() public {
        vm.chainId(1);
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        new Bridge(address(this), makeAddr("notAContract"), 8453, _config(), bytes32(0), bytes32(0));
    }

    function testConstructorRejectsAZeroRemoteChainId() public {
        vm.chainId(1);
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        new Bridge(address(this), address(ethToken), 0, _config(), bytes32(0), bytes32(0));
    }

    function testConstructorRejectsARemoteChainEqualToTheLocalOne() public {
        vm.chainId(1);
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        new Bridge(address(this), address(ethToken), 1, _config(), bytes32(0), bytes32(0));
    }

    /// @dev Audit B4-02. `mintFromBurn` narrows the source chain ID to `uint64` for the token, so a
    ///      pairing with a counterpart above that range could register and burn but never mint.
    ///      The largest representable ID is still accepted. The mirror guard on the local chain ID
    ///      cannot be tested: `vm.chainId` refuses values at or above 2**64 - 1.
    function testConstructorRejectsACounterpartChainIdAboveUint64() public {
        vm.chainId(1);
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        new Bridge(address(this), address(ethToken), uint256(type(uint64).max) + 1, _config(), bytes32(0), bytes32(0));

        Bridge bridge =
            new Bridge(address(this), address(ethToken), type(uint64).max, _config(), bytes32(0), bytes32(0));
        assertEq(bridge.counterpartChainId(), type(uint64).max);
    }

    // ---------------------------------------------------------------
    // onLocalChain
    // ---------------------------------------------------------------

    function testFunctionsRefuseToRunOnTheWrongChain() public {
        // `localChainId` is immutable from deployment, so a fork that changes chain ID disables the
        // bridge rather than letting it operate under a new identity.
        vm.chainId(999);
        vm.expectRevert(Bridge.WrongChain.selector);
        ethBridge.refundDeposit(bytes32(uint256(1)));
    }

    // ---------------------------------------------------------------
    // lockForBridge argument validation
    // ---------------------------------------------------------------

    function testLockRefusesBeforeTheCounterpartIsConfigured() public {
        Bridge unpaired = _unpairedBridge();
        bytes32 hashlock = sha256(abi.encodePacked(SECRET));
        uint64 refundAfter = uint64(block.timestamp + 30 minutes);
        uint64 burnBefore = uint64(block.timestamp + 90 minutes);

        // The counterpart check is the first statement in the function, so the caller is irrelevant.
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        unpaired.lockForBridge(_party(alice), UNIT, 0, 0, hashlock, refundAfter, burnBefore);
    }

    function testLockRejectsInvalidRecipientsAndAmounts() public {
        vm.chainId(1);
        bytes32 hashlock = sha256(abi.encodePacked(SECRET));
        uint64 refundAfter = uint64(block.timestamp + 30 minutes);
        uint64 burnBefore = uint64(block.timestamp + 90 minutes);

        vm.prank(alice);
        vm.expectRevert(Bridge.InvalidParty.selector);
        ethBridge.lockForBridge(bytes32(0), UNIT, 0, 0, hashlock, refundAfter, burnBefore);

        // A party that is not a well-formed EVM encoding: the upper twelve bytes must be zero.
        bytes32 dirty = _party(alice) | bytes32(uint256(1) << 160);
        vm.prank(alice);
        vm.expectRevert(Bridge.InvalidParty.selector);
        ethBridge.lockForBridge(dirty, UNIT, 0, 0, hashlock, refundAfter, burnBefore);

        // The counterpart bridge would be minting to itself on the destination.
        vm.prank(alice);
        vm.expectRevert(Bridge.InvalidParty.selector);
        ethBridge.lockForBridge(_party(address(baseBridge)), UNIT, 0, 0, hashlock, refundAfter, burnBefore);

        vm.prank(alice);
        vm.expectRevert(Bridge.InvalidAmount.selector);
        ethBridge.lockForBridge(_party(alice), 0, 0, 0, hashlock, refundAfter, burnBefore);
    }

    // ---------------------------------------------------------------
    // Recovery of stray tokens
    // ---------------------------------------------------------------

    /// @dev Audit B4-03. Tokens sent straight to the bridge are not escrow and were stuck forever.
    ///      Only the amount above `totalLocked` can leave, only to a real recipient, and only by
    ///      the administrator; the escrow stays refundable in full.
    function testRecoverExcessReturnsOnlyWhatIsNotEscrowed() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        vm.chainId(1);
        vm.prank(alice);
        ethToken.transfer(address(ethBridge), 7 * UNIT); // a mistake, not a lock
        assertEq(ethToken.balanceOf(address(ethBridge)), 107 * UNIT);

        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, bytes32(0))
        );
        ethBridge.recoverExcess(bob);
        vm.expectRevert(Bridge.InvalidAmount.selector);
        ethBridge.recoverExcess(address(0));
        vm.expectRevert(Bridge.InvalidAmount.selector);
        ethBridge.recoverExcess(address(ethBridge));

        vm.expectEmit(true, true, true, true, address(ethBridge));
        emit Bridge.ExcessRecovered(bob, 7 * UNIT);
        ethBridge.recoverExcess(bob);
        assertEq(ethToken.balanceOf(bob), 7 * UNIT);
        assertEq(ethToken.balanceOf(address(ethBridge)), 100 * UNIT, "escrow untouched");
        assertEq(ethBridge.totalLocked(), 100 * UNIT);

        // Nothing above the escrow is left, so a second call is refused rather than touching it.
        vm.expectRevert(Bridge.InvalidAmount.selector);
        ethBridge.recoverExcess(bob);

        // And the escrow is still refundable in full.
        vm.warp(t.refundAfter);
        ethBridge.refundDeposit(ethBridge.computeTransferId(t));
        assertEq(ethToken.balanceOf(alice), 993 * UNIT);
        _assertConservation();
    }

    /// @dev Audit B4-01. The destination token refuses bridge mints to itself, so a transfer to it
    ///      would burn on the source and never mint, and the registry could never be honestly
    ///      cancelled. Refused at lock, before anything is escrowed, and again at registration for a
    ///      source bridge that lacks the lock-side check.
    function testDestinationTokenIsNeverAValidRecipient() public {
        vm.chainId(1);
        bytes32 hashlock = sha256(abi.encodePacked(SECRET));
        uint64 refundAfter = uint64(block.timestamp + 30 minutes);
        uint64 burnBefore = uint64(block.timestamp + 90 minutes);

        vm.prank(alice);
        vm.expectRevert(Bridge.InvalidParty.selector);
        ethBridge.lockForBridge(_party(address(baseToken)), UNIT, 0, 0, hashlock, refundAfter, burnBefore);
        assertEq(ethToken.balanceOf(alice), 1000 * UNIT, "nothing escrowed");
        assertEq(ethBridge.nonce(), 0);

        // A transfer naming the destination token, as an unguarded source bridge would emit it, is
        // refused by the destination before a registry is opened, and so is one naming the bridge.
        Bridge.Transfer memory t = Bridge.Transfer({
            sourceChainId: 1,
            sourceBridge: _party(address(ethBridge)),
            sourceToken: _party(address(ethToken)),
            destinationChainId: 8453,
            destinationBridge: _party(address(baseBridge)),
            destinationToken: _party(address(baseToken)),
            nonce: 0,
            depositor: _party(alice),
            recipient: _party(address(baseToken)),
            amount: UNIT,
            minimumRecipientAmount: 0,
            hashlock: hashlock,
            refundAfter: refundAfter,
            burnBefore: burnBefore
        });
        vm.chainId(8453);
        Bridge.Receipt memory r = _receipt(1);
        bytes32 receiptHash = keccak256(abi.encode(r));
        Bridge.Certificate memory c =
            _cert(baseBridge, baseBridge.LOCK_FINALIZED(), baseBridge.computeTransferId(t), receiptHash);
        vm.expectRevert(Bridge.InvalidTransfer.selector);
        baseBridge.registerTransfer(t, r, c);

        t.recipient = _party(address(baseBridge));
        c = _cert(baseBridge, baseBridge.LOCK_FINALIZED(), baseBridge.computeTransferId(t), receiptHash);
        vm.expectRevert(Bridge.InvalidTransfer.selector);
        baseBridge.registerTransfer(t, r, c);
        assertEq(
            uint256(baseBridge.getRegistry(baseBridge.computeTransferId(t)).status), uint256(Bridge.RegistryStatus.None)
        );
    }

    function testLockRejectsAZeroHashlock() public {
        vm.chainId(1);
        vm.prank(alice);
        vm.expectRevert(Bridge.InvalidPreimage.selector);
        ethBridge.lockForBridge(
            _party(alice),
            UNIT,
            0,
            0,
            bytes32(0),
            uint64(block.timestamp + 30 minutes),
            uint64(block.timestamp + 90 minutes)
        );
    }

    function testLockRejectsDeadlinesInThePastOrOutOfOrder() public {
        vm.chainId(1);
        bytes32 hashlock = sha256(abi.encodePacked(SECRET));

        // refundAfter must be in the future.
        vm.prank(alice);
        vm.expectRevert(Bridge.InvalidDeadline.selector);
        ethBridge.lockForBridge(
            _party(alice), UNIT, 0, 0, hashlock, uint64(block.timestamp), uint64(block.timestamp + 1)
        );

        // burnBefore must be strictly after refundAfter, or the burn and cancel windows overlap.
        uint64 refundAfter = uint64(block.timestamp + 30 minutes);
        vm.prank(alice);
        vm.expectRevert(Bridge.InvalidDeadline.selector);
        ethBridge.lockForBridge(_party(alice), UNIT, 0, 0, hashlock, refundAfter, refundAfter);
    }

    // ---------------------------------------------------------------
    // Registry and supply entry points
    // ---------------------------------------------------------------

    function testCancelRegistrationRejectsARegistryThatWasNeverOpened() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);

        vm.chainId(8453);
        Bridge.Receipt memory receipt = _receipt(9);
        bytes32 id = baseBridge.computeTransferId(t);
        Bridge.Certificate memory certificate =
            _cert(baseBridge, baseBridge.REFUND_FINALIZED(), id, keccak256(abi.encode(receipt)));

        // No `registerTransfer` happened, so the registry is still `None`.
        vm.expectRevert(Bridge.InvalidState.selector);
        baseBridge.cancelRegistration(t, receipt, certificate);
    }

    function testReportRemoteSupplyRefusesBeforeTheCounterpartIsConfigured() public {
        Bridge unpaired = _unpairedBridge();
        Bridge.SupplyCheckpoint memory checkpoint = Bridge.SupplyCheckpoint(1, keccak256("block"), 1);
        Bridge.Certificate memory empty;

        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        unpaired.reportRemoteSupply(checkpoint, empty);
    }

    // ---------------------------------------------------------------
    // Read API
    // ---------------------------------------------------------------

    function testValidatorsReturnsBothConfiguredGroups() public view {
        (address[] memory groupA, address[] memory groupB) = ethBridge.validators();

        assertEq(groupA.length, 3);
        assertEq(groupB.length, 3);
        for (uint256 i; i < 3; ++i) {
            assertEq(groupA[i], vm.addr(11 + i));
            assertEq(groupB[i], vm.addr(21 + i));
            assertEq(ethBridge.validatorGroup(groupA[i]), 1);
            assertEq(ethBridge.validatorGroup(groupB[i]), 2);
        }
    }
}
