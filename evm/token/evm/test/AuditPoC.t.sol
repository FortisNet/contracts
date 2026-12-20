// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Test} from "forge-std/Test.sol";
import {BridgeTestFixture} from "./helpers/BridgeTestFixture.sol";
import {InterledgerBridge as Bridge} from "../src/InterledgerBridge.sol";
import {FortisNetToken} from "../src/FortisNetToken.sol";
import {ChainTypes} from "../src/ChainTypes.sol";
import {HTLCEscrow} from "../src/HTLCEscrow.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @dev Rejects every incoming native transfer.
contract RejectsEther {
    function lock(HTLCEscrow escrow, address beneficiary, bytes32 hashlock, uint64 expiry)
        external
        payable
        returns (bytes32)
    {
        return escrow.lockNative{value: msg.value}(beneficiary, hashlock, expiry);
    }

    receive() external payable {
        revert("no ether");
    }
}

contract AuditPoC is BridgeTestFixture {
    // ---------------------------------------------------------------
    // 1. Resolved: the token has no blacklist, so escrowed funds cannot be frozen per account.
    // ---------------------------------------------------------------
    function testTokenHasNoBlacklistEntryPoint() public {
        (bool ok,) = address(ethToken).call(abi.encodeWithSignature("setBlacklist(address,bool)", alice, true));
        assertFalse(ok);
        (ok,) = address(ethToken).call(abi.encodeWithSignature("BLACKLISTER_ROLE()"));
        assertFalse(ok);
    }

    function testDepositorCanAlwaysRefundAndCancelProcessing() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        vm.warp(t.refundAfter);
        ethBridge.refundDeposit(id);
        assertEq(ethToken.balanceOf(alice), 1000 * UNIT);

        t = _lock(100 * UNIT);
        id = ethBridge.computeTransferId(t);
        _register(baseBridge, t);
        _process(ethBridge, id);
        vm.chainId(1);
        vm.warp(t.burnBefore);
        ethBridge.cancelProcessing(id);
        assertEq(ethToken.balanceOf(alice), 1000 * UNIT);
        assertEq(ethBridge.totalLocked(), 0);
    }

    // ---------------------------------------------------------------
    // 2. Bridge admin alone mints unbacked tokens (no source burn).
    // ---------------------------------------------------------------
    uint256 private constant KEY_A = 0xBADBEEF;
    uint256 private constant KEY_B = 0xBADBEEF2;

    function _rogueTransfer() private view returns (Bridge.Transfer memory t) {
        t = Bridge.Transfer({
            sourceChainId: 1,
            sourceBridge: _party(address(ethBridge)),
            sourceToken: _party(address(ethToken)),
            destinationChainId: 8453,
            destinationBridge: _party(address(baseBridge)),
            destinationToken: _party(address(baseToken)),
            nonce: 999,
            depositor: _party(vm.addr(KEY_A)),
            recipient: _party(vm.addr(KEY_A)),
            amount: 1_000_000_000 * UNIT,
            minimumRecipientAmount: 0,
            hashlock: sha256(abi.encodePacked(SECRET)),
            refundAfter: uint64(block.timestamp + 30 minutes),
            burnBefore: uint64(block.timestamp + 90 minutes)
        });
    }

    function _installRogueValidators() private {
        Bridge.ValidatorConfig memory rogue;
        rogue.groupA = new address[](1);
        rogue.groupB = new address[](1);
        rogue.groupA[0] = vm.addr(KEY_A);
        rogue.groupB[0] = vm.addr(KEY_B);
        rogue.quorumA = 1;
        rogue.quorumB = 1;
        baseBridge.proposeValidators(rogue);
    }

    /// @dev Mitigated, not removed: the administrator can still rotate to its own keys and raise the
    ///      limit, but both now wait the fixed 2-day `CONFIG_DELAY` in public, and the guardian (or
    ///      the token's emergency pauser, for the limit) can cancel either inside that window.
    function testRogueRotationAndLimitIncreaseWaitTheDelayAndCanBeCancelled() public {
        vm.chainId(8453);
        uint256 maxSupply = baseToken.MAX_SUPPLY();
        baseToken.proposeMaxBridgeMintAmount(maxSupply);
        _installRogueValidators();

        vm.expectPartialRevert(Bridge.ProposalNotReady.selector);
        baseBridge.activateValidators();
        vm.expectPartialRevert(FortisNetToken.ProposalNotReady.selector);
        baseToken.activateMaxBridgeMintAmount();

        address guardian = makeAddr("guardian");
        baseBridge.grantRole(baseBridge.GUARDIAN_ROLE(), guardian);
        baseToken.grantRole(baseToken.BRIDGE_MINTER_PAUSE_ROLE(), guardian);
        vm.startPrank(guardian);
        baseBridge.cancelValidatorProposal();
        baseToken.cancelMaxBridgeMintAmountProposal();
        vm.stopPrank();

        vm.warp(block.timestamp + baseBridge.CONFIG_DELAY());
        vm.expectRevert(Bridge.NoPendingValidators.selector);
        baseBridge.activateValidators();
        vm.expectRevert(FortisNetToken.NoPendingMaxBridgeMintAmount.selector);
        baseToken.activateMaxBridgeMintAmount();
        assertEq(baseBridge.validatorEpoch(), 1);
    }

    /// @dev What remains if nobody reacts within the 2-day window: an administrator that controls
    ///      the bridge can still mint unbacked supply. The delay buys time; monitoring of
    ///      `ValidatorsProposed` and `MaxBridgeMintAmountProposed` has to use it.
    function testBridgeAdminMintsUnbackedSupplyIfNobodyCancelsWithinTheDelay() public {
        vm.chainId(8453);
        baseToken.proposeMaxBridgeMintAmount(baseToken.MAX_SUPPLY());
        _installRogueValidators();
        vm.warp(block.timestamp + baseBridge.CONFIG_DELAY());
        baseBridge.activateValidators();
        baseToken.activateMaxBridgeMintAmount();

        Bridge.Transfer memory t = _rogueTransfer();
        bytes32 id = baseBridge.computeTransferId(t);

        Bridge.Receipt memory r = _receipt(7);
        baseBridge.registerTransfer(t, r, _rogueCert(baseBridge.LOCK_FINALIZED(), id, keccak256(abi.encode(r))));

        Bridge.BurnEvidence memory ev = _evidence(0);
        baseBridge.mintFromBurn(t, ev, _rogueCert(baseBridge.BURN_FINALIZED(), id, keccak256(abi.encode(ev))));

        assertEq(baseToken.balanceOf(vm.addr(KEY_A)), 1_000_000_000 * UNIT);
        assertEq(ethBridge.totalBurned(), 0); // nothing was ever burned on the source
    }

    function _rogueCert(bytes32 stage, bytes32 id, bytes32 evidenceHash)
        private
        view
        returns (Bridge.Certificate memory c)
    {
        c.epoch = baseBridge.validatorEpoch();
        c.validUntil = uint64(block.timestamp + 1 days);
        bytes32 digest = baseBridge.attestationDigest(stage, id, evidenceHash, c.epoch, c.validUntil);
        c.signaturesA = new bytes[](1);
        c.signaturesB = new bytes[](1);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(KEY_A, digest);
        c.signaturesA[0] = abi.encodePacked(r, s, v);
        (v, r, s) = vm.sign(KEY_B, digest);
        c.signaturesB[0] = abi.encodePacked(r, s, v);
    }

    function _mintArgs(Bridge destination, Bridge.Transfer memory t)
        private
        returns (Bridge.BurnEvidence memory ev, Bridge.Certificate memory c)
    {
        vm.chainId(destination.localChainId());
        ev = _evidence(FortisNetToken(ChainTypes.toEvmAddress(t.sourceToken)).totalSupply());
        c = _cert(
            destination, destination.BURN_FINALIZED(), destination.computeTransferId(t), keccak256(abi.encode(ev))
        );
    }

    // ---------------------------------------------------------------
    // 3. Raising the destination bridge fee after a burn strands funds.
    // ---------------------------------------------------------------
    function testBridgeFeeIncreaseStrandsBurnedTransfer() public {
        // Alice demands the full amount on the destination (correct while the fee is 0).
        Bridge.Transfer memory t =
            _lockOnMinimumAndRecipient(ethBridge, ethToken, 100 * UNIT, 100 * UNIT, 100 * UNIT, alice);
        bytes32 id = ethBridge.computeTransferId(t);
        _register(baseBridge, t);
        _process(ethBridge, id);
        _burn(ethBridge, id);
        assertEq(ethBridge.totalBurned(), 100 * UNIT);

        // Admin turns the destination bridge fee on after the source burn.
        vm.chainId(8453);
        baseToken.setTreasury(address(0xFEE));
        baseToken.setBridgeFee(200);

        (Bridge.BurnEvidence memory ev, Bridge.Certificate memory c) = _mintArgs(baseBridge, t);
        vm.expectRevert(abi.encodeWithSignature("MinimumRecipientAmountNotMet(uint256,uint256)", 98 * UNIT, 100 * UNIT));
        baseBridge.mintFromBurn(t, ev, c);

        // Source funds are burned and the mint is permanently blocked at this fee.
        assertEq(uint256(baseBridge.getRegistry(id).status), uint256(Bridge.RegistryStatus.AwaitingBurn));
    }

    // ---------------------------------------------------------------
    // 4. Destination local cap exhaustion strands a burned transfer.
    // ---------------------------------------------------------------
    function testDestinationCapExhaustionStrandsBurnedTransfer() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        _register(baseBridge, t);
        _process(ethBridge, id);
        _burn(ethBridge, id);

        // Destination is already at its local cap, as after a full genesis mint on that chain.
        vm.chainId(8453);
        deal(address(baseToken), bob, baseToken.MAX_SUPPLY(), true);

        (Bridge.BurnEvidence memory ev, Bridge.Certificate memory c) = _mintArgs(baseBridge, t);
        vm.expectRevert(
            abi.encodeWithSignature(
                "CapExceeded(uint256,uint256)", baseToken.MAX_SUPPLY() + 100 * UNIT, baseToken.MAX_SUPPLY()
            )
        );
        baseBridge.mintFromBurn(t, ev, c);
    }

    // ---------------------------------------------------------------
    // 5. Replacing / clearing the bridge minter strands burned transfers.
    // ---------------------------------------------------------------
    function testClearingBridgeMinterStrandsBurnedTransfer() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        _register(baseBridge, t);
        _process(ethBridge, id);
        _burn(ethBridge, id);

        (Bridge.BurnEvidence memory ev, Bridge.Certificate memory c) = _mintArgs(baseBridge, t);
        baseToken.clearBridgeMinter();

        vm.expectRevert();
        baseBridge.mintFromBurn(t, ev, c);
        assertEq(
            uint256(baseBridge.getRegistry(baseBridge.computeTransferId(t)).status),
            uint256(Bridge.RegistryStatus.AwaitingBurn)
        );
    }

    // ---------------------------------------------------------------
    // 6. Resolved: the token has no global pause; only bridge minting can be stopped.
    // ---------------------------------------------------------------
    function testTokenHasNoGlobalPauseAndBridgePauseLeavesEscrowAndTransfersLive() public {
        (bool ok,) = address(ethToken).call(abi.encodeWithSignature("pause()"));
        assertFalse(ok);
        (ok,) = address(ethToken).call(abi.encodeWithSignature("PAUSER_ROLE()"));
        assertFalse(ok);

        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);

        ethToken.pauseBridge();
        vm.warp(t.refundAfter);
        ethBridge.refundDeposit(id);

        vm.prank(alice);
        ethToken.transfer(bob, 1);
        assertEq(ethToken.balanceOf(bob), 1);
    }

    // ---------------------------------------------------------------
    // 7. HTLCEscrow: a depositor that rejects ETH loses its escrow.
    // ---------------------------------------------------------------
    function testNativeEscrowIsUnrecoverableForNonPayableDepositor() public {
        HTLCEscrow escrow = new HTLCEscrow(address(this));
        RejectsEther depositor = new RejectsEther();
        vm.deal(address(depositor), 1 ether);

        bytes32 hashlock = sha256(abi.encodePacked(SECRET));
        uint64 expiry = uint64(block.timestamp + 1 hours);
        bytes32 escrowId = depositor.lock{value: 1 ether}(escrow, bob, hashlock, expiry);

        vm.warp(expiry);
        vm.prank(address(depositor));
        vm.expectRevert();
        escrow.refund(escrowId);

        // The admin cannot rescue it: it is accounted as reserved.
        vm.expectRevert(abi.encodeWithSignature("NotRecoverable()"));
        escrow.recoverNative(payable(address(this)), 1 ether);
        assertEq(address(escrow).balance, 1 ether);
    }

    receive() external payable {}

    // ---------------------------------------------------------------
    // 8. Fee rounding: dust transfers are free under a 2% fee.
    // ---------------------------------------------------------------
    function testFeeRoundsDownToZeroForSmallTransfers() public {
        ethToken.setTreasury(address(0xFEE));
        ethToken.setTransferFee(200); // 2%, the hardcoded maximum

        vm.prank(alice);
        ethToken.transfer(bob, 49); // 49 * 200 / 10000 == 0
        assertEq(ethToken.balanceOf(address(0xFEE)), 0);
        assertEq(ethToken.balanceOf(bob), 49);
    }

    // ---------------------------------------------------------------
    // 9. cancelRegistration cannot race burnTransfer: both sides use burnBefore
    //    as the point after which source burning is permanently disallowed.
    // ---------------------------------------------------------------
    function testCancelledRegistryWaitsUntilSourceBurnDeadline() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        _register(baseBridge, t);
        _process(ethBridge, id);

        // Destination cannot cancel while the source can still burn.
        vm.chainId(8453);
        Bridge.Receipt memory refundReceipt = _receipt(9);
        Bridge.Certificate memory cc =
            _cert(baseBridge, baseBridge.REFUND_FINALIZED(), id, keccak256(abi.encode(refundReceipt)));
        vm.expectRevert(abi.encodeWithSignature("InvalidDeadline()"));
        baseBridge.cancelRegistration(t, refundReceipt, cc);
        assertEq(uint256(baseBridge.getRegistry(id).status), uint256(Bridge.RegistryStatus.AwaitingBurn));

        // Once the burn deadline passes, source cancellation and destination
        // cancellation are safe and the source can no longer burn.
        vm.warp(t.burnBefore);
        baseBridge.cancelRegistration(t, refundReceipt, cc);
        assertEq(uint256(baseBridge.getRegistry(id).status), uint256(Bridge.RegistryStatus.Cancelled));

        vm.chainId(1);
        vm.warp(t.burnBefore);
        ethBridge.cancelProcessing(id);
        (Bridge.DepositStatus status,) = ethBridge.deposits(id);
        assertEq(uint256(status), uint256(Bridge.DepositStatus.Cancelled));
        assertEq(ethToken.balanceOf(alice), 1000 * UNIT);
    }

    // ---------------------------------------------------------------
    // 10. The equivalent race on the SOURCE side is correctly closed.
    // ---------------------------------------------------------------
    function testSourceCancelAndBurnAreDisjointByBurnBefore() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        _register(baseBridge, t);
        _process(ethBridge, id);

        vm.chainId(1);
        vm.warp(t.burnBefore);
        ethBridge.cancelProcessing(id); // allowed only at/after burnBefore
        Bridge.Certificate memory c = _cert(ethBridge, ethBridge.AUTHORIZE_BURN(), id, keccak256(abi.encode(0)));
        vm.expectRevert(abi.encodeWithSignature("InvalidState()"));
        ethBridge.burnTransfer(id, SECRET, c); // burn is impossible after cancellation
    }
}
