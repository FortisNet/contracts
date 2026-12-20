// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BridgeTestFixture} from "./helpers/BridgeTestFixture.sol";
import {InterledgerBridge as Bridge} from "../src/InterledgerBridge.sol";
import {FortisNetToken} from "../src/FortisNetToken.sol";
import {TokenConfig} from "./helpers/TokenConfig.sol";
import {ChainTypes} from "../src/ChainTypes.sol";

using TokenConfig for FortisNetToken;

/// @dev End-to-end bridge flows with every bridge and token event asserted in order, followed by the
///      cancellation paths and the edge cases around them. `InterledgerBridge.t.sol` proves the state
///      machine's races and replay guards; this file proves what an indexer or a reconciliation job
///      would actually observe, and that every terminal state is final.
contract InterledgerBridgeFlowTest is BridgeTestFixture {
    /// @dev Mint with burn evidence unique to the transfer, so several transfers can complete into
    ///      the same destination token without tripping its source-burn replay key.
    function _mintUnique(Bridge destination, Bridge.Transfer memory t)
        internal
        returns (Bridge.BurnEvidence memory evidence)
    {
        vm.chainId(destination.localChainId());
        bytes32 id = destination.computeTransferId(t);
        evidence = _evidenceFor(id, FortisNetToken(ChainTypes.toEvmAddress(t.sourceToken)).totalSupply());
        Bridge.Certificate memory c =
            _cert(destination, destination.BURN_FINALIZED(), id, keccak256(abi.encode(evidence)));
        destination.mintFromBurn(t, evidence, c);
    }

    /// @dev Lock, register, process and burn 100 XFN from eth to base, leaving a transfer that is
    ///      ready to mint. Returns the mint arguments with the chain already switched to base.
    function _burnedAndReadyToMint()
        internal
        returns (Bridge.Transfer memory t, bytes32 id, Bridge.BurnEvidence memory evidence, Bridge.Certificate memory c)
    {
        t = _lock(100 * UNIT);
        id = ethBridge.computeTransferId(t);
        _register(baseBridge, t);
        _process(ethBridge, id);
        _burn(ethBridge, id);
        vm.chainId(8453);
        evidence = _evidence(900 * UNIT);
        c = _cert(baseBridge, baseBridge.BURN_FINALIZED(), id, keccak256(abi.encode(evidence)));
    }

    function _copy(Bridge.Transfer memory t) internal pure returns (Bridge.Transfer memory) {
        return abi.decode(abi.encode(t), (Bridge.Transfer));
    }

    // ------------------------------------------------------------------------
    // HAPPY PATH, EVERY EVENT
    // ------------------------------------------------------------------------

    function testHappyPathEmitsEveryBridgeAndTokenEventInOrder() public {
        uint256 amount = 100 * UNIT;
        Bridge.Transfer memory expected = Bridge.Transfer({
            sourceChainId: 1,
            sourceBridge: _party(address(ethBridge)),
            sourceToken: _party(address(ethToken)),
            destinationChainId: 8453,
            destinationBridge: _party(address(baseBridge)),
            destinationToken: _party(address(baseToken)),
            nonce: ethBridge.nonce(),
            depositor: _party(alice),
            recipient: _party(bob),
            amount: amount,
            minimumRecipientAmount: 0,
            hashlock: sha256(abi.encodePacked(SECRET)),
            refundAfter: uint64(block.timestamp + 30 minutes),
            burnBefore: uint64(block.timestamp + 90 minutes)
        });
        bytes32 id = ethBridge.computeTransferId(expected);

        _lockExpectingEvents(expected, id);
        _registerExpectingEvents(expected, id);
        bytes32 registryReceiptHash = _processExpectingEvents(id);
        _burnExpectingEvents(id, registryReceiptHash, amount);
        _mintExpectingEvents(expected, id);
        _assertConservation();
    }

    /// @dev 1. Lock on the source: the escrow transfer, then the bridge's commitment to every field.
    function _lockExpectingEvents(Bridge.Transfer memory expected, bytes32 id) internal {
        vm.startPrank(alice);
        ethToken.approve(address(ethBridge), expected.amount);
        vm.expectEmit(true, true, true, true, address(ethToken));
        emit IERC20.Transfer(alice, address(ethBridge), expected.amount);
        vm.expectEmit(true, true, true, true, address(ethBridge));
        emit Bridge.TransferLocked(id, expected);
        bytes32 lockedId = ethBridge.lockForBridge(
            expected.recipient,
            expected.amount,
            expected.amount,
            expected.minimumRecipientAmount,
            expected.hashlock,
            expected.refundAfter,
            expected.burnBefore
        );
        vm.stopPrank();
        assertEq(lockedId, id);
        (Bridge.DepositStatus status,) = ethBridge.deposits(id);
        assertEq(uint256(status), uint256(Bridge.DepositStatus.Locked));
        assertEq(ethBridge.totalLocked(), expected.amount);
    }

    /// @dev 2. Register on the destination. Anyone may relay; the relayer is recorded, not trusted.
    function _registerExpectingEvents(Bridge.Transfer memory expected, bytes32 id) internal {
        vm.chainId(8453);
        Bridge.Receipt memory lockReceipt = _receipt(1);
        Bridge.Certificate memory c =
            _cert(baseBridge, baseBridge.LOCK_FINALIZED(), id, keccak256(abi.encode(lockReceipt)));
        vm.expectEmit(true, true, true, true, address(baseBridge));
        emit Bridge.TransferRegistered(id, bob, lockReceipt);
        vm.prank(bob);
        baseBridge.registerTransfer(expected, lockReceipt, c);
        Bridge.Registry memory registry = baseBridge.getRegistry(id);
        assertEq(uint256(registry.status), uint256(Bridge.RegistryStatus.AwaitingBurn));
        assertEq(registry.registeredBy, bob);
        assertEq(registry.lockReceipt.transactionReference, lockReceipt.transactionReference);
    }

    /// @dev 3. Mark the source deposit as processing, bound to the destination registry receipt.
    function _processExpectingEvents(bytes32 id) internal returns (bytes32 registryReceiptHash) {
        vm.chainId(1);
        Bridge.Receipt memory registryReceipt = _receipt(2);
        registryReceiptHash = keccak256(abi.encode(registryReceipt));
        Bridge.Certificate memory c = _cert(ethBridge, ethBridge.REGISTRY_FINALIZED(), id, registryReceiptHash);
        vm.expectEmit(true, true, true, true, address(ethBridge));
        emit Bridge.TransferProcessing(id, registryReceipt);
        ethBridge.markProcessing(id, registryReceipt, c);
        (Bridge.DepositStatus status, bytes32 storedHash) = ethBridge.deposits(id);
        assertEq(uint256(status), uint256(Bridge.DepositStatus.Processing));
        assertEq(storedHash, registryReceiptHash);
    }

    /// @dev 4. Burn on the source: the token's ERC-20 burn and its BridgeBurn provenance, then the
    ///      bridge's own record, all carrying the same transfer ID.
    function _burnExpectingEvents(bytes32 id, bytes32 registryReceiptHash, uint256 amount) internal {
        Bridge.Certificate memory c = _cert(ethBridge, ethBridge.AUTHORIZE_BURN(), id, registryReceiptHash);
        vm.expectEmit(true, true, true, true, address(ethToken));
        emit IERC20.Transfer(address(ethBridge), address(0), amount);
        vm.expectEmit(true, true, true, true, address(ethToken));
        emit FortisNetToken.BridgeBurn(id, address(ethBridge), 8453, uint128(amount));
        vm.expectEmit(true, true, true, true, address(ethBridge));
        emit Bridge.TransferBurned(id, amount, 1000 * UNIT - amount, registryReceiptHash);
        ethBridge.burnTransfer(id, SECRET, c);
        assertEq(ethToken.totalSupply(), 1000 * UNIT - amount);
        assertEq(ethToken.balanceOf(address(ethBridge)), 0);
        assertEq(ethBridge.totalLocked(), 0);
        assertEq(ethBridge.totalBurned(), amount);
        (Bridge.DepositStatus status,) = ethBridge.deposits(id);
        assertEq(uint256(status), uint256(Bridge.DepositStatus.Burned));
    }

    /// @dev 5. Mint on the destination: the token's ERC-20 mint and its BridgeMint provenance, then
    ///      the bridge's record. No fee is configured, so no BridgeFeeCollected and gross equals net.
    ///      Then the final state on both sides and the token's own record of the mint.
    function _mintExpectingEvents(Bridge.Transfer memory expected, bytes32 id) internal {
        vm.chainId(8453);
        Bridge.BurnEvidence memory evidence = _evidence(ethToken.totalSupply());
        Bridge.Certificate memory c =
            _cert(baseBridge, baseBridge.BURN_FINALIZED(), id, keccak256(abi.encode(evidence)));
        vm.expectEmit(true, true, true, true, address(baseToken));
        emit IERC20.Transfer(address(0), bob, expected.amount);
        vm.expectEmit(true, true, true, true, address(baseToken));
        emit FortisNetToken.BridgeMint(
            id,
            1,
            evidence.receipt.transactionReference,
            uint32(evidence.receipt.index),
            bob,
            uint128(expected.amount),
            uint128(expected.amount)
        );
        vm.expectEmit(true, true, true, true, address(baseBridge));
        emit Bridge.TransferMinted(id, bob, expected.amount, expected.amount, 0, evidence);
        baseBridge.mintFromBurn(expected, evidence, c);

        assertEq(baseToken.balanceOf(bob), expected.amount);
        assertEq(baseToken.totalSupply(), expected.amount);
        assertEq(baseBridge.totalMinted(), expected.amount);
        Bridge.Registry memory registry = baseBridge.getRegistry(id);
        assertEq(uint256(registry.status), uint256(Bridge.RegistryStatus.Minted));
        assertEq(registry.burnEvidence.receipt.transactionReference, evidence.receipt.transactionReference);
        assertEq(registry.burnEvidence.supplyAfterBurn, ethToken.totalSupply());

        FortisNetToken.BridgeMintRecord memory record = baseToken.getBridgeMintRecords(id);
        assertEq(record.sourceChainId, 1);
        assertEq(record.sourceBurnIndex, uint32(evidence.receipt.index));
        assertEq(record.recipient, bob);
        assertEq(record.sourceBurnReference, evidence.receipt.transactionReference);
        assertEq(record.grossAmount, uint128(expected.amount));
        assertEq(record.recipientAmount, uint128(expected.amount));
        bytes32 sourceBurnId =
            baseToken.computeSourceBurnId(1, evidence.receipt.transactionReference, uint32(evidence.receipt.index));
        assertEq(baseToken.bridgeMintTransferIdsBySourceBurn(sourceBurnId), id);
    }

    function testMintWithBridgeFeeEmitsBridgeFeeCollectedAndSplitsTheGrossExactly() public {
        baseToken.setTreasury(bob);
        baseToken.setBridgeFee(200);
        (Bridge.Transfer memory t, bytes32 id, Bridge.BurnEvidence memory evidence, Bridge.Certificate memory c) =
            _burnedAndReadyToMint();

        // Recipient leg, treasury leg, fee provenance, mint provenance, then the bridge's record.
        vm.expectEmit(true, true, true, true, address(baseToken));
        emit IERC20.Transfer(address(0), alice, 98 * UNIT);
        vm.expectEmit(true, true, true, true, address(baseToken));
        emit IERC20.Transfer(address(0), bob, 2 * UNIT);
        vm.expectEmit(true, true, true, true, address(baseToken));
        emit FortisNetToken.BridgeFeeCollected(id, alice, bob, uint128(100 * UNIT), uint128(2 * UNIT));
        vm.expectEmit(true, true, true, true, address(baseToken));
        emit FortisNetToken.BridgeMint(
            id,
            1,
            evidence.receipt.transactionReference,
            uint32(evidence.receipt.index),
            alice,
            uint128(100 * UNIT),
            uint128(98 * UNIT)
        );
        vm.expectEmit(true, true, true, true, address(baseBridge));
        emit Bridge.TransferMinted(id, alice, 100 * UNIT, 98 * UNIT, 2 * UNIT, evidence);
        baseBridge.mintFromBurn(t, evidence, c);

        assertEq(baseToken.balanceOf(alice), 98 * UNIT);
        assertEq(baseToken.balanceOf(bob), 2 * UNIT);
        assertEq(baseToken.totalSupply(), 100 * UNIT, "recipient and treasury legs sum to the burned amount");
        FortisNetToken.BridgeMintRecord memory record = baseToken.getBridgeMintRecords(id);
        assertEq(record.grossAmount, 100 * UNIT);
        assertEq(record.recipientAmount, 98 * UNIT);
        _assertConservation();
    }

    function testDustTransferUnderAFeeMintsInFullWithoutAFeeEvent() public {
        baseToken.setTreasury(bob);
        baseToken.setBridgeFee(200);
        // 49 base units at 2% rounds the fee down to zero.
        Bridge.Transfer memory t = _lock(49);
        bytes32 id = ethBridge.computeTransferId(t);
        _register(baseBridge, t);
        _process(ethBridge, id);
        _burn(ethBridge, id);

        vm.recordLogs();
        _mint(baseBridge, t);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != FortisNetToken.BridgeFeeCollected.selector, "no fee, so no fee event");
        }
        assertEq(baseToken.balanceOf(alice), 49);
        assertEq(baseToken.balanceOf(bob), 0);
        assertEq(baseToken.getBridgeMintRecords(id).recipientAmount, 49);
        _assertConservation();
    }

    function testReverseDirectionSwapsTheChainIdsInTheTokenEvents() public {
        Bridge.Transfer memory outgoing = _lock(100 * UNIT);
        _complete(ethBridge, baseBridge, outgoing);
        assertEq(baseToken.balanceOf(alice), 100 * UNIT);

        // Alice sends 60 back from base to eth, to bob.
        vm.chainId(8453);
        Bridge.Transfer memory incoming = _lockOn(baseBridge, baseToken, 60 * UNIT, bob);
        bytes32 id = baseBridge.computeTransferId(incoming);
        assertEq(incoming.sourceChainId, 8453);
        assertEq(incoming.destinationChainId, 1);
        _register(ethBridge, incoming);
        _process(baseBridge, id);

        vm.chainId(8453);
        (, bytes32 receiptHash) = baseBridge.deposits(id);
        Bridge.Certificate memory c = _cert(baseBridge, baseBridge.AUTHORIZE_BURN(), id, receiptHash);
        vm.expectEmit(true, true, true, true, address(baseToken));
        emit FortisNetToken.BridgeBurn(id, address(baseBridge), 1, uint128(60 * UNIT));
        vm.expectEmit(true, true, true, true, address(baseBridge));
        emit Bridge.TransferBurned(id, 60 * UNIT, 40 * UNIT, receiptHash);
        baseBridge.burnTransfer(id, SECRET, c);

        vm.chainId(1);
        Bridge.BurnEvidence memory evidence = _evidence(40 * UNIT);
        c = _cert(ethBridge, ethBridge.BURN_FINALIZED(), id, keccak256(abi.encode(evidence)));
        vm.expectEmit(true, true, true, true, address(ethToken));
        emit FortisNetToken.BridgeMint(
            id,
            8453,
            evidence.receipt.transactionReference,
            uint32(evidence.receipt.index),
            bob,
            uint128(60 * UNIT),
            uint128(60 * UNIT)
        );
        vm.expectEmit(true, true, true, true, address(ethBridge));
        emit Bridge.TransferMinted(id, bob, 60 * UNIT, 60 * UNIT, 0, evidence);
        ethBridge.mintFromBurn(incoming, evidence, c);

        assertEq(ethToken.balanceOf(bob), 60 * UNIT);
        assertEq(ethToken.totalSupply(), 960 * UNIT);
        assertEq(baseToken.totalSupply(), 40 * UNIT);
        assertEq(ethToken.getBridgeMintRecords(id).sourceChainId, 8453);
        _assertConservation();
    }

    /// @dev The reconciliation the token events exist for: from token logs alone, every BridgeBurn on
    ///      the source pairs with exactly one BridgeMint on the destination by transfer ID, and the
    ///      burned amount equals the minted gross.
    function testTokenBurnAndMintEventsReconcileOneToOneByTransferId() public {
        vm.recordLogs();
        Bridge.Transfer memory first = _lock(100 * UNIT);
        bytes32 firstId = ethBridge.computeTransferId(first);
        _register(baseBridge, first);
        _process(ethBridge, firstId);
        _burn(ethBridge, firstId);
        _mintUnique(baseBridge, first);

        Bridge.Transfer memory second = _lockOn(ethBridge, ethToken, 250 * UNIT, bob);
        bytes32 secondId = ethBridge.computeTransferId(second);
        _register(baseBridge, second);
        _process(ethBridge, secondId);
        _burn(ethBridge, secondId);
        _mintUnique(baseBridge, second);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32[] memory burnedIds = new bytes32[](2);
        uint256[] memory burnedAmounts = new uint256[](2);
        bytes32[] memory mintedIds = new bytes32[](2);
        uint256[] memory mintedGross = new uint256[](2);
        uint256 burns;
        uint256 mints;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(ethToken) && logs[i].topics[0] == FortisNetToken.BridgeBurn.selector) {
                burnedIds[burns] = logs[i].topics[1];
                // Transfer ID, bridge and destination chain are the three indexed fields.
                assertEq(uint256(logs[i].topics[3]), 8453, "every burn on eth names base as its destination");
                burnedAmounts[burns] = abi.decode(logs[i].data, (uint128));
                ++burns;
            }
            if (logs[i].emitter == address(baseToken) && logs[i].topics[0] == FortisNetToken.BridgeMint.selector) {
                // Transfer ID, source chain and recipient are indexed; the burn reference, burn index
                // and the two amounts are the data.
                (,, uint128 grossAmount,) = abi.decode(logs[i].data, (bytes32, uint32, uint128, uint128));
                assertEq(uint256(logs[i].topics[2]), 1, "every mint on base names eth as its source");
                mintedIds[mints] = logs[i].topics[1];
                mintedGross[mints] = grossAmount;
                ++mints;
            }
        }
        assertEq(burns, 2, "two burns");
        assertEq(mints, 2, "two mints");
        assertEq(burnedIds[0], firstId);
        assertEq(burnedIds[1], secondId);
        for (uint256 i; i < burns; ++i) {
            bool matched;
            for (uint256 j; j < mints; ++j) {
                if (mintedIds[j] != burnedIds[i]) continue;
                assertEq(mintedGross[j], burnedAmounts[i], "minted gross must equal the burned amount");
                matched = true;
            }
            assertTrue(matched, "every burn has exactly one mint with the same transfer ID");
        }
        assertEq(burnedAmounts[0] + burnedAmounts[1], 350 * UNIT);
        assertEq(ethToken.totalSupply(), 650 * UNIT);
        assertEq(baseToken.totalSupply(), 350 * UNIT);
        _assertConservation();
    }

    // ------------------------------------------------------------------------
    // CANCELLATION AND FINALITY
    // ------------------------------------------------------------------------

    function testRefundEmitsTransferRefundedReturnsFundsToTheDepositorAndIsFinal() public {
        // Depositor alice, recipient bob: the refund must go to the depositor regardless of caller.
        Bridge.Transfer memory t = _lockOn(ethBridge, ethToken, 100 * UNIT, bob);
        bytes32 id = ethBridge.computeTransferId(t);
        assertEq(ethToken.balanceOf(alice), 900 * UNIT);

        vm.warp(t.refundAfter);
        vm.expectEmit(true, true, true, true, address(ethToken));
        emit IERC20.Transfer(address(ethBridge), alice, 100 * UNIT);
        vm.expectEmit(true, true, true, true, address(ethBridge));
        emit Bridge.TransferRefunded(id, alice, 100 * UNIT, false);
        vm.prank(bob);
        ethBridge.refundDeposit(id);

        assertEq(ethToken.balanceOf(alice), 1000 * UNIT);
        assertEq(ethToken.balanceOf(bob), 0);
        assertEq(ethToken.totalSupply(), 1000 * UNIT, "a refund is not a burn");
        (Bridge.DepositStatus status,) = ethBridge.deposits(id);
        assertEq(uint256(status), uint256(Bridge.DepositStatus.Refunded));
        assertEq(ethBridge.totalLocked(), 0);
        assertEq(ethBridge.totalRefunded(), 100 * UNIT);
        assertEq(ethBridge.totalBurned(), 0);

        // Refunded is terminal: nothing else can happen to this deposit.
        Bridge.Receipt memory r = _receipt(2);
        Bridge.Certificate memory c = _cert(ethBridge, ethBridge.REGISTRY_FINALIZED(), id, keccak256(abi.encode(r)));
        vm.expectRevert(Bridge.InvalidState.selector);
        ethBridge.refundDeposit(id);
        vm.expectRevert(Bridge.InvalidState.selector);
        ethBridge.markProcessing(id, r, c);
        vm.expectRevert(Bridge.InvalidState.selector);
        ethBridge.burnTransfer(id, SECRET, c);
        vm.expectRevert(Bridge.InvalidState.selector);
        ethBridge.cancelProcessing(id);

        // And the destination can no longer open a registry for it: the lock window has closed.
        vm.chainId(8453);
        r = _receipt(1);
        c = _cert(baseBridge, baseBridge.LOCK_FINALIZED(), id, keccak256(abi.encode(r)));
        vm.expectRevert(Bridge.InvalidDeadline.selector);
        baseBridge.registerTransfer(t, r, c);
        assertEq(uint256(baseBridge.getRegistry(id).status), uint256(Bridge.RegistryStatus.None));
        _assertConservation();
    }

    function testCancelProcessingEmitsTransferRefundedAndTheDestinationMirrorsItWithRegistryCancelled() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        _register(baseBridge, t);
        _process(ethBridge, id);
        (, bytes32 receiptHash) = ethBridge.deposits(id);
        Bridge.Certificate memory burnCert = _cert(ethBridge, ethBridge.AUTHORIZE_BURN(), id, receiptHash);

        // Before the burn deadline: cancellation and ordinary refund are both refused.
        vm.warp(t.burnBefore - 1);
        vm.expectRevert(Bridge.InvalidDeadline.selector);
        ethBridge.cancelProcessing(id);
        vm.expectRevert(Bridge.InvalidState.selector);
        ethBridge.refundDeposit(id);

        // At the deadline the burn window closes and cancellation opens in the same second, so the
        // two outcomes can never both happen.
        vm.warp(t.burnBefore);
        vm.expectRevert(Bridge.InvalidDeadline.selector);
        ethBridge.burnTransfer(id, SECRET, burnCert);
        vm.expectEmit(true, true, true, true, address(ethToken));
        emit IERC20.Transfer(address(ethBridge), alice, 100 * UNIT);
        vm.expectEmit(true, true, true, true, address(ethBridge));
        emit Bridge.TransferRefunded(id, alice, 100 * UNIT, true);
        vm.prank(bob);
        ethBridge.cancelProcessing(id);

        assertEq(ethToken.balanceOf(alice), 1000 * UNIT);
        (Bridge.DepositStatus status,) = ethBridge.deposits(id);
        assertEq(uint256(status), uint256(Bridge.DepositStatus.Cancelled));
        assertEq(ethBridge.totalLocked(), 0);
        assertEq(ethBridge.totalRefunded(), 100 * UNIT);
        assertEq(ethBridge.totalBurned(), 0);

        // Cancelled is terminal on the source.
        vm.expectRevert(Bridge.InvalidState.selector);
        ethBridge.burnTransfer(id, SECRET, burnCert);
        vm.expectRevert(Bridge.InvalidState.selector);
        ethBridge.cancelProcessing(id);
        vm.expectRevert(Bridge.InvalidState.selector);
        ethBridge.refundDeposit(id);

        // The destination mirrors the cancellation. It needs both groups to attest the finalized
        // refund; group A alone is refused.
        vm.chainId(8453);
        Bridge.Receipt memory refundReceipt = _receipt(4);
        bytes32 refundHash = keccak256(abi.encode(refundReceipt));
        Bridge.Certificate memory groupAOnly = _cert(baseBridge, baseBridge.REFUND_FINALIZED(), id, refundHash);
        groupAOnly.signaturesB = new bytes[](0);
        vm.expectRevert(Bridge.InvalidCertificate.selector);
        baseBridge.cancelRegistration(t, refundReceipt, groupAOnly);

        Bridge.Certificate memory c = _cert(baseBridge, baseBridge.REFUND_FINALIZED(), id, refundHash);
        vm.expectEmit(true, true, true, true, address(baseBridge));
        emit Bridge.RegistryCancelled(id, refundReceipt);
        baseBridge.cancelRegistration(t, refundReceipt, c);
        Bridge.Registry memory registry = baseBridge.getRegistry(id);
        assertEq(uint256(registry.status), uint256(Bridge.RegistryStatus.Cancelled));
        assertEq(registry.refundReceipt.transactionReference, refundReceipt.transactionReference);

        // Cancelled is terminal on the destination too: no mint, no second cancellation, and no
        // re-registration, whose window closed at refundAfter.
        Bridge.BurnEvidence memory evidence = _evidence(1000 * UNIT);
        c = _cert(baseBridge, baseBridge.BURN_FINALIZED(), id, keccak256(abi.encode(evidence)));
        vm.expectRevert(Bridge.InvalidState.selector);
        baseBridge.mintFromBurn(t, evidence, c);
        c = _cert(baseBridge, baseBridge.REFUND_FINALIZED(), id, refundHash);
        vm.expectRevert(Bridge.InvalidState.selector);
        baseBridge.cancelRegistration(t, refundReceipt, c);
        Bridge.Receipt memory lockReceipt = _receipt(1);
        c = _cert(baseBridge, baseBridge.LOCK_FINALIZED(), id, keccak256(abi.encode(lockReceipt)));
        vm.expectRevert(Bridge.InvalidDeadline.selector);
        baseBridge.registerTransfer(t, lockReceipt, c);
        assertEq(baseToken.totalSupply(), 0);
        assertEq(baseBridge.totalMinted(), 0);
        _assertConservation();
    }

    function testCompletedTransferCannotBeRefundedCancelledOrMintedAgain() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        _complete(ethBridge, baseBridge, t);

        // Long after every deadline, the source deposit is still Burned and untouchable.
        vm.chainId(1);
        vm.warp(t.burnBefore + 30 days);
        vm.expectRevert(Bridge.InvalidState.selector);
        ethBridge.refundDeposit(id);
        vm.expectRevert(Bridge.InvalidState.selector);
        ethBridge.cancelProcessing(id);
        (, bytes32 receiptHash) = ethBridge.deposits(id);
        Bridge.Certificate memory c = _cert(ethBridge, ethBridge.AUTHORIZE_BURN(), id, receiptHash);
        vm.expectRevert(Bridge.InvalidState.selector);
        ethBridge.burnTransfer(id, SECRET, c);

        // And a minted registry can neither be cancelled nor minted again, even with fresh evidence.
        vm.chainId(8453);
        Bridge.Receipt memory refundReceipt = _receipt(4);
        c = _cert(baseBridge, baseBridge.REFUND_FINALIZED(), id, keccak256(abi.encode(refundReceipt)));
        vm.expectRevert(Bridge.InvalidState.selector);
        baseBridge.cancelRegistration(t, refundReceipt, c);
        Bridge.BurnEvidence memory evidence = _evidenceFor(id, 900 * UNIT);
        c = _cert(baseBridge, baseBridge.BURN_FINALIZED(), id, keccak256(abi.encode(evidence)));
        vm.expectRevert(Bridge.InvalidState.selector);
        baseBridge.mintFromBurn(t, evidence, c);

        assertEq(uint256(baseBridge.getRegistry(id).status), uint256(Bridge.RegistryStatus.Minted));
        assertEq(baseToken.balanceOf(alice), 100 * UNIT);
        assertEq(ethToken.totalSupply(), 900 * UNIT);
        _assertConservation();
    }

    // ------------------------------------------------------------------------
    // STRANDED MINTS AND THEIR RECOVERY
    // ------------------------------------------------------------------------

    function testMintIsStrandedWhileTheDestinationBridgeIsPausedAndResumesWhenLifted() public {
        (Bridge.Transfer memory t, bytes32 id, Bridge.BurnEvidence memory evidence, Bridge.Certificate memory c) =
            _burnedAndReadyToMint();
        baseToken.pauseBridge();

        vm.expectRevert(FortisNetToken.BridgeMintingPaused.selector);
        baseBridge.mintFromBurn(t, evidence, c);
        Bridge.Registry memory registry = baseBridge.getRegistry(id);
        assertEq(uint256(registry.status), uint256(Bridge.RegistryStatus.AwaitingBurn), "bridge state rolled back");
        assertEq(registry.burnEvidence.receipt.transactionReference, bytes32(0), "evidence not stored on failure");
        assertEq(baseBridge.totalMinted(), 0);
        assertEq(baseToken.totalSupply(), 0);

        // The same certificate settles the transfer once the stop is lifted.
        baseToken.unpauseBridge();
        vm.expectEmit(true, true, true, true, address(baseToken));
        emit FortisNetToken.BridgeMint(
            id,
            1,
            evidence.receipt.transactionReference,
            uint32(evidence.receipt.index),
            alice,
            uint128(100 * UNIT),
            uint128(100 * UNIT)
        );
        baseBridge.mintFromBurn(t, evidence, c);
        assertEq(uint256(baseBridge.getRegistry(id).status), uint256(Bridge.RegistryStatus.Minted));
        _assertConservation();
    }

    function testMintIsStrandedWhileTheBridgeLimitIsBelowTheTransferAndResumesWhenRaised() public {
        (Bridge.Transfer memory t, bytes32 id, Bridge.BurnEvidence memory evidence, Bridge.Certificate memory c) =
            _burnedAndReadyToMint();
        baseToken.setMaxBridgeMintAmount(50 * UNIT);

        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.BridgeMintAmountTooHigh.selector, 100 * UNIT, 50 * UNIT));
        baseBridge.mintFromBurn(t, evidence, c);
        assertEq(uint256(baseBridge.getRegistry(id).status), uint256(Bridge.RegistryStatus.AwaitingBurn));

        // Raising waits out `CONFIG_DELAY`, longer than the certificate lives; validators reissue it
        // for the same transfer and evidence, since minting has no deadline.
        baseToken.raiseMaxBridgeMintAmount(100 * UNIT);
        c = _cert(baseBridge, baseBridge.BURN_FINALIZED(), id, keccak256(abi.encode(evidence)));
        baseBridge.mintFromBurn(t, evidence, c);
        assertEq(baseToken.balanceOf(alice), 100 * UNIT);
        _assertConservation();
    }

    /// @dev The token's second replay key. A registry opened for a transfer that was never locked
    ///      on the source, with a validly signed certificate, is exactly what a faulty or dishonest
    ///      validator set could produce. Reusing an already-minted source burn as its evidence is
    ///      refused by the token itself, independently of the bridge, and the failed mint rolls back.
    function testTheSameSourceBurnCannotBeMintedTwiceUnderADifferentTransferId() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        _complete(ethBridge, baseBridge, t);

        Bridge.Transfer memory forged = _copy(t);
        forged.nonce = t.nonce + 1;
        vm.chainId(8453);
        bytes32 forgedId = baseBridge.computeTransferId(forged);
        Bridge.Receipt memory lockReceipt = _receipt(5);
        baseBridge.registerTransfer(
            forged,
            lockReceipt,
            _cert(baseBridge, baseBridge.LOCK_FINALIZED(), forgedId, keccak256(abi.encode(lockReceipt)))
        );

        Bridge.BurnEvidence memory reused = _evidence(900 * UNIT);
        Bridge.Certificate memory c =
            _cert(baseBridge, baseBridge.BURN_FINALIZED(), forgedId, keccak256(abi.encode(reused)));
        bytes32 sourceBurnId =
            baseToken.computeSourceBurnId(1, reused.receipt.transactionReference, uint32(reused.receipt.index));
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.SourceBurnAlreadyMinted.selector, sourceBurnId, id));
        baseBridge.mintFromBurn(forged, reused, c);

        assertEq(uint256(baseBridge.getRegistry(forgedId).status), uint256(Bridge.RegistryStatus.AwaitingBurn));
        assertEq(baseBridge.totalMinted(), 100 * UNIT);
        assertEq(baseToken.totalSupply(), 100 * UNIT);
        assertEq(baseToken.getBridgeMintRecords(forgedId).sourceBurnReference, bytes32(0));
    }
}
