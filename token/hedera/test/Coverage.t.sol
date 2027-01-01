// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {StdStorage, stdStorage} from "forge-std/Test.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {HederaResponseCodes as Codes} from "hiero-contracts/common/HederaResponseCodes.sol";
import {ChainTypes} from "xfn-evm/ChainTypes.sol";
import {FortisNetTokenController as Controller} from "../src/FortisNetTokenController.sol";
import {InterledgerBridgeHedera as Bridge} from "../src/InterledgerBridgeHedera.sol";
import {BridgeHarness} from "./helpers/BridgeHarness.sol";
import {ControllerFixture} from "./FortisNetTokenController.t.sol";
import {PairFixture} from "./InterledgerBridgeHedera.t.sol";

/// @dev The refusals and side paths of the controller that the other tests do not reach: what maintenance
///      does when there is nothing to act on, and what a new proposal does to one that is waiting.
contract FortisNetTokenControllerMaintenanceTest is ControllerFixture {
    function testCancellingNeedsARoleAndSomethingToCancel() public {
        vm.startPrank(alice);
        vm.expectRevert(_missingRole(alice, pauseRole));
        controller.cancelBridgeMinterProposal();
        vm.expectRevert(_missingRole(alice, pauseRole));
        controller.cancelMaxBridgeMintAmountProposal();
        vm.expectRevert(_missingRole(alice, pauseRole));
        controller.cancelChainProposal(CHAIN);
        vm.expectRevert(_missingRole(alice, pauseRole));
        controller.cancelBridgeFeeProposal();
        vm.stopPrank();

        vm.startPrank(admin);
        vm.expectRevert(Controller.NoPendingBridgeMinter.selector);
        controller.cancelBridgeMinterProposal();
        vm.expectRevert(Controller.NoPendingMaxBridgeMintAmount.selector);
        controller.cancelMaxBridgeMintAmountProposal();
        vm.expectRevert(abi.encodeWithSelector(Controller.NoPendingChain.selector, CHAIN));
        controller.cancelChainProposal(CHAIN);
        vm.stopPrank();
    }

    function testANewBridgeProposalWithdrawsTheWaitingOne() public {
        BridgeHarness other = new BridgeHarness(controller);
        vm.startPrank(admin);
        controller.proposeBridgeMinter(address(bridge));
        vm.expectEmit(address(controller));
        emit Controller.BridgeMinterProposalCancelled(address(bridge));
        controller.proposeBridgeMinter(address(other));
        vm.stopPrank();
        (address candidate,,) = controller.getPendingBridgeMinter();
        assertEq(candidate, address(other));
    }

    function testRemovingTheBridgeNeedsOneAndWithdrawsItsSuccessor() public {
        vm.prank(admin);
        vm.expectRevert(Controller.BridgeMinterUnchanged.selector);
        controller.clearBridgeMinter();

        _openBridge();
        BridgeHarness other = new BridgeHarness(controller);
        vm.startPrank(admin);
        // The bridge that mints already cannot be proposed again.
        vm.expectRevert(Controller.BridgeMinterUnchanged.selector);
        controller.proposeBridgeMinter(address(bridge));
        controller.proposeBridgeMinter(address(other));
        vm.expectEmit(address(controller));
        emit Controller.BridgeMinterProposalCancelled(address(other));
        controller.clearBridgeMinter();
        vm.stopPrank();

        assertEq(controller.getBridgeMinter(), address(0));
        assertFalse(controller.hasRole(minterRole, address(bridge)));
        (address candidate, uint48 readyAt,) = controller.getPendingBridgeMinter();
        assertEq(candidate, address(0));
        assertEq(readyAt, 0);
        vm.expectRevert(Controller.NoPendingBridgeMinter.selector);
        controller.activateBridgeMinter();
    }

    function testAMintLimitProposalIsShownReplacedAndWithdrawnByLowering() public {
        uint256 limit = controller.getMaxBridgeMintAmount();
        uint256 start = vm.getBlockTimestamp();
        vm.startPrank(admin);
        controller.proposeMaxBridgeMintAmount(limit + 1);
        (uint256 pending, uint48 readyAt, uint48 expiresAt) = controller.getPendingMaxBridgeMintAmount();
        assertEq(pending, limit + 1);
        assertEq(readyAt, start + 2 days);
        assertEq(expiresAt, start + 9 days);

        vm.expectEmit(address(controller));
        emit Controller.MaxBridgeMintAmountProposalCancelled(limit + 1);
        controller.proposeMaxBridgeMintAmount(limit + 2);

        vm.expectEmit(address(controller));
        emit Controller.MaxBridgeMintAmountProposalCancelled(limit + 2);
        controller.setMaxBridgeMintAmount(limit - 1);
        vm.stopPrank();

        (pending, readyAt, expiresAt) = controller.getPendingMaxBridgeMintAmount();
        assertEq(pending + readyAt + expiresAt, 0);
        assertEq(controller.getMaxBridgeMintAmount(), limit - 1);
        vm.expectRevert(Controller.NoPendingMaxBridgeMintAmount.selector);
        controller.activateMaxBridgeMintAmount();
    }

    function testAChainProposalIsShownWhileItWaits() public {
        (uint8 chainType, uint48 readyAt, uint48 expiresAt) = controller.getPendingChain(CHAIN);
        assertEq(uint256(chainType) + readyAt + expiresAt, 0);

        uint256 start = vm.getBlockTimestamp();
        vm.prank(admin);
        controller.proposeChain(CHAIN, ChainTypes.EVM);
        (chainType, readyAt, expiresAt) = controller.getPendingChain(CHAIN);
        assertEq(chainType, ChainTypes.EVM);
        assertEq(readyAt, start + 2 days);
        assertEq(expiresAt, start + 9 days);

        vm.warp(start + 9 days + 1);
        (chainType, readyAt, expiresAt) = controller.getPendingChain(CHAIN);
        assertEq(uint256(chainType) + readyAt + expiresAt, 0);
    }

    function testOrdinaryRolesAreRevokedAndTheMinterRoleIsNobodysToRenounce() public {
        vm.startPrank(admin);
        controller.grantRole(pauseRole, alice);
        controller.revokeRole(pauseRole, alice);
        assertFalse(controller.hasRole(pauseRole, alice));
        // Renouncing for someone else is refused as for any role, before the minter rule.
        vm.expectRevert(IAccessControl.AccessControlBadConfirmation.selector);
        controller.renounceRole(minterRole, alice);
        vm.stopPrank();
    }

    /// @dev The wait for an administrator handover is itself changed with a wait, and can be withdrawn.
    function testTheHandoverDelayChangesOnlyAfterAWait() public {
        assertEq(controller.defaultAdminDelay(), 2 days);
        vm.prank(alice);
        vm.expectRevert(_missingRole(alice, bytes32(0)));
        controller.changeDefaultAdminDelay(1);

        vm.startPrank(admin);
        controller.changeDefaultAdminDelay(5 days);
        assertEq(controller.defaultAdminDelay(), 2 days);
        controller.rollbackDefaultAdminDelay();
        vm.warp(vm.getBlockTimestamp() + 5 days + 1);
        assertEq(controller.defaultAdminDelay(), 2 days);

        controller.changeDefaultAdminDelay(5 days);
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 5 days + 1);
        assertEq(controller.defaultAdminDelay(), 5 days);
    }

    function testRecoveryRefusesNothingAndNowhere() public {
        vm.deal(address(controller), 5);
        vm.startPrank(admin);
        vm.expectRevert(Controller.InvalidAmount.selector);
        controller.recoverERC20(IERC20(address(token)), bob, 0);
        vm.expectRevert(Controller.InvalidAddress.selector);
        controller.recoverHbar(payable(address(0)));
        vm.expectRevert(Controller.InvalidAddress.selector);
        controller.recoverHbar(payable(address(controller)));
        vm.stopPrank();
        assertEq(address(controller).balance, 5);
    }

    /// @dev The delivery check reads the response code out of the trial's revert. Any other failure of the
    ///      trial has no code to read, and must count as "cannot deliver", never as success.
    function testADeliveryTrialThatFailsForAnotherReasonIsNotASuccess() public {
        vm.mockCallRevert(
            address(controller), abi.encodeWithSelector(Controller.simulateDelivery.selector), "out of gas"
        );
        assertEq(controller.checkDelivery(bob, 5), Codes.UNKNOWN);
        vm.clearMockedCalls();
        assertEq(controller.checkDelivery(bob, 5), Codes.SUCCESS);
    }
}

/// @dev The refusals and maintenance of the Hedera bridge that the flow tests do not reach.
contract InterledgerBridgeHederaMaintenanceTest is PairFixture {
    using stdStorage for StdStorage;

    bytes32 internal guardianRole;
    bytes32 internal hashlock = sha256(abi.encodePacked(SECRET));

    function setUp() public override {
        super.setUp();
        vm.chainId(HEDERA);
        guardianRole = hedera.GUARDIAN_ROLE();
    }

    /// @dev A certificate of both groups over any ID; `_cert` signs only for a transfer.
    function _certFor(Bridge bridge, bytes32 stage, bytes32 id, bytes32 evidence)
        internal
        returns (Bridge.Certificate memory c)
    {
        vm.chainId(uint64(bridge.localChainId()));
        c.epoch = bridge.validatorEpoch();
        c.validUntil = uint64(vm.getBlockTimestamp() + 1 days);
        bytes32 digest = bridge.attestationDigest(stage, id, evidence, c.epoch, c.validUntil);
        c.signaturesA = _sign(digest, 11, 12);
        c.signaturesB = _sign(digest, 21, 22);
    }

    function _swapped() internal pure returns (Bridge.ValidatorConfig memory next) {
        next = _config();
        (next.groupA, next.groupB) = (next.groupB, next.groupA);
    }

    // ---------------------------------------------------------------- deployment and pairing

    function testDeploymentFailsIfTheBridgeCannotAssociate() public {
        vm.mockCall(
            address(token),
            abi.encodeWithSignature("associate()"),
            abi.encode(int64(Codes.TOKEN_NOT_ASSOCIATED_TO_ACCOUNT))
        );
        vm.expectRevert(Bridge.AssociationFailed.selector);
        new Bridge(admin, address(controller), ETHEREUM, _config(), bytes32(0), bytes32(0));
    }

    function testAnUnpairedBridgeDoesNothingAndPairsOnce() public {
        Bridge fresh = new Bridge(admin, address(controller), ETHEREUM, _config(), bytes32(0), bytes32(0));
        uint64 soon = uint64(vm.getBlockTimestamp() + 1 hours);
        Bridge.Certificate memory none;

        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        fresh.lockForBridge(_party(bob), UNIT, UNIT, 0, hashlock, soon, soon + 1);
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        fresh.reportRemoteSupply(Bridge.SupplyCheckpoint(1, keccak256("block"), 1), none);

        vm.startPrank(admin);
        // Neither part may be missing or be more than an address.
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        fresh.setCounterpart(bytes32(0), _party(address(ethToken)));
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        fresh.setCounterpart(_party(address(ethereum)), bytes32(type(uint256).max));
        fresh.setCounterpart(_party(address(ethereum)), _party(address(ethToken)));
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        fresh.setCounterpart(_party(address(ethereum)), _party(address(ethToken)));
        vm.stopPrank();
        assertEq(fresh.counterpartBridge(), _party(address(ethereum)));
        assertEq(fresh.counterpartChainType(), ChainTypes.EVM);
    }

    // ---------------------------------------------------------------- the steps of a transfer

    function testALockThatCouldNeverArriveIsRefused() public {
        uint64 refund = uint64(vm.getBlockTimestamp() + 30 minutes);
        uint64 burn = refund + 1 hours;
        uint256 amount = 100 * UNIT;
        vm.startPrank(alice);
        token.approve(address(hedera), amount);

        vm.expectRevert(Bridge.InvalidAmount.selector);
        hedera.lockForBridge(_party(bob), 0, 0, 0, hashlock, refund, burn);
        bytes32[3] memory nobody = [bytes32(0), _party(address(ethereum)), _party(address(ethToken))];
        for (uint256 i; i < nobody.length; ++i) {
            vm.expectRevert(Bridge.InvalidParty.selector);
            hedera.lockForBridge(nobody[i], amount, amount, 0, hashlock, refund, burn);
        }
        vm.expectRevert(Bridge.InvalidPreimage.selector);
        hedera.lockForBridge(_party(bob), amount, amount, 0, bytes32(0), refund, burn);
        // The refund time must lie ahead, and the burn deadline after it.
        vm.expectRevert(Bridge.InvalidDeadline.selector);
        hedera.lockForBridge(_party(bob), amount, amount, 0, hashlock, uint64(vm.getBlockTimestamp()), burn);
        vm.expectRevert(Bridge.InvalidDeadline.selector);
        hedera.lockForBridge(_party(bob), amount, amount, 0, hashlock, refund, refund);
        // Asking for more than is sent, at the bridge or at the recipient.
        vm.expectRevert(Bridge.InvalidAmount.selector);
        hedera.lockForBridge(_party(bob), amount, amount + 1, 0, hashlock, refund, burn);
        vm.expectRevert(Bridge.InvalidAmount.selector);
        hedera.lockForBridge(_party(bob), amount, amount, amount + 1, hashlock, refund, burn);
        vm.stopPrank();

        assertEq(token.balanceOf(alice), 1_000 * UNIT);
        assertEq(hedera.totalLocked(), 0);
        assertEq(hedera.nonce(), 0);
    }

    function testRegistrationRunsOnceAndOnlyBeforeTheRefundTime() public {
        Bridge.Transfer memory t = _lock(ethereum, bob, 100 * UNIT);
        _register(hedera, t);
        Bridge.Receipt memory r = _receipt(t, "lock");
        Bridge.Certificate memory c = _cert(hedera, hedera.LOCK_FINALIZED(), t, keccak256(abi.encode(r)));
        vm.expectRevert(Bridge.InvalidState.selector);
        hedera.registerTransfer(t, r, c);

        Bridge.Transfer memory late = _lock(ethereum, bob, UNIT);
        r = _receipt(late, "lock");
        c = _cert(hedera, hedera.LOCK_FINALIZED(), late, keccak256(abi.encode(r)));
        vm.warp(late.refundAfter);
        vm.expectRevert(Bridge.InvalidDeadline.selector);
        hedera.registerTransfer(late, r, c);
        assertEq(uint8(hedera.getRegistry(hedera.computeTransferId(late)).status), uint8(Bridge.RegistryStatus.None));
    }

    function testProcessingAndBurningKeepTheirDeadlines() public {
        Bridge.Transfer memory t = _lock(hedera, bob, 100 * UNIT);
        bytes32 id = hedera.computeTransferId(t);
        uint256 start = vm.getBlockTimestamp();
        Bridge.Receipt memory r = _receipt(t, "registry");
        Bridge.Certificate memory c = _cert(hedera, hedera.REGISTRY_FINALIZED(), t, keccak256(abi.encode(r)));

        // Nothing is locked under another ID, and a deposit that is only locked is not in processing.
        vm.expectRevert(Bridge.InvalidState.selector);
        hedera.markProcessing(bytes32(uint256(1)), r, c);
        vm.expectRevert(Bridge.InvalidState.selector);
        hedera.cancelProcessing(id);

        // From the refund time on the deposit is the depositor's again, so it cannot enter processing.
        vm.warp(t.refundAfter);
        vm.expectRevert(Bridge.InvalidDeadline.selector);
        hedera.markProcessing(id, r, c);
        vm.warp(start);
        hedera.markProcessing(id, r, c);

        (, bytes32 receiptHash) = hedera.deposits(id);
        c = _cert(hedera, hedera.AUTHORIZE_BURN(), t, receiptHash);
        vm.warp(t.burnBefore - 1);
        vm.expectRevert(Bridge.InvalidDeadline.selector);
        hedera.cancelProcessing(id);
        // At the burn deadline the burn is refused and the refund opens: never both.
        vm.warp(t.burnBefore);
        vm.expectRevert(Bridge.InvalidDeadline.selector);
        hedera.burnTransfer(id, SECRET, c);
        hedera.cancelProcessing(id);

        assertEq(token.balanceOf(alice), 1_000 * UNIT);
        assertEq(token.totalSupply(), GENESIS);
        assertEq(hedera.totalLocked(), 0);
        assertEq(hedera.totalRefunded(), 100 * UNIT);
    }

    /// @dev The transfer was refunded on Ethereum. Closing its registry here is what stops it from ever
    ///      being minted, and it waits for the burn deadline so that a burn can no longer happen there.
    function testARefundedTransferClosesItsRegistryForGood() public {
        Bridge.Transfer memory t = _lock(ethereum, bob, 100 * UNIT);
        bytes32 id = hedera.computeTransferId(t);
        Bridge.Receipt memory r = _receipt(t, "refund");
        bytes32 evidence = keccak256(abi.encode(r));
        Bridge.Certificate memory c = _cert(hedera, hedera.REFUND_FINALIZED(), t, evidence);

        vm.expectRevert(Bridge.InvalidState.selector);
        hedera.cancelRegistration(t, r, c);
        _register(hedera, t);
        vm.expectRevert(Bridge.InvalidDeadline.selector);
        hedera.cancelRegistration(t, r, c);

        vm.warp(t.burnBefore);
        // It takes both groups, and a certificate for this step.
        Bridge.Certificate memory half = _cert(hedera, hedera.REFUND_FINALIZED(), t, evidence);
        half.signaturesB = new bytes[](0);
        vm.expectRevert(Bridge.InvalidCertificate.selector);
        hedera.cancelRegistration(t, r, half);
        Bridge.Certificate memory other = _cert(hedera, hedera.BURN_FINALIZED(), t, evidence);
        vm.expectRevert(Bridge.InvalidSignature.selector);
        hedera.cancelRegistration(t, r, other);
        Bridge.Receipt memory empty;
        vm.expectRevert(Bridge.InvalidReceipt.selector);
        hedera.cancelRegistration(t, empty, c);

        vm.expectEmit(address(hedera));
        emit Bridge.RegistryCancelled(id, r);
        hedera.cancelRegistration(t, r, c);
        Bridge.Registry memory registry = hedera.getRegistry(id);
        assertEq(uint8(registry.status), uint8(Bridge.RegistryStatus.Cancelled));
        assertEq(registry.refundReceipt.transactionReference, r.transactionReference);

        // Closed: neither cancelled again nor minted, whatever the validators sign afterwards.
        vm.expectRevert(Bridge.InvalidState.selector);
        hedera.cancelRegistration(t, r, c);
        Bridge.BurnEvidence memory e = Bridge.BurnEvidence(_receipt(t, "burn"), 1);
        Bridge.Certificate memory mint = _cert(hedera, hedera.BURN_FINALIZED(), t, keccak256(abi.encode(e)));
        vm.expectRevert(Bridge.InvalidState.selector);
        hedera.mintFromBurn(t, e, mint);
        assertEq(token.totalSupply(), GENESIS);
        assertEq(token.balanceOf(bob), 0);
        assertEq(hedera.totalMinted(), 0);
    }

    function testTheOtherChainsSupplyIsRecordedForwardOnly() public {
        bytes32 stage = hedera.SUPPLY_FINALIZED();
        Bridge.SupplyCheckpoint memory s = Bridge.SupplyCheckpoint(10, keccak256("block 10"), 5 * UNIT);
        Bridge.Certificate memory c = _certFor(hedera, stage, bytes32(0), keccak256(abi.encode(s)));

        // Group A alone does not do.
        Bridge.Certificate memory half = _certFor(hedera, stage, bytes32(0), keccak256(abi.encode(s)));
        half.signaturesB = new bytes[](0);
        vm.expectRevert(Bridge.InvalidCertificate.selector);
        hedera.reportRemoteSupply(s, half);

        vm.expectEmit(address(hedera));
        emit Bridge.RemoteSupplyUpdated(10, keccak256("block 10"), 5 * UNIT);
        hedera.reportRemoteSupply(s, c);
        (uint256 number, bytes32 hash, uint256 total) = hedera.remoteSupply();
        assertEq(number, 10);
        assertEq(hash, keccak256("block 10"));
        assertEq(total, 5 * UNIT);

        // Not the same block again, not an earlier one, and not one without a hash.
        vm.expectRevert(Bridge.InvalidReceipt.selector);
        hedera.reportRemoteSupply(s, c);
        vm.expectRevert(Bridge.InvalidReceipt.selector);
        hedera.reportRemoteSupply(Bridge.SupplyCheckpoint(9, keccak256("block 9"), 1), c);
        vm.expectRevert(Bridge.InvalidReceipt.selector);
        hedera.reportRemoteSupply(Bridge.SupplyCheckpoint(11, bytes32(0), 1), c);

        // It changes nothing that can be minted.
        assertEq(token.totalSupply(), GENESIS);
    }

    function testACertificateExpiresAndBelongsToOneSetOfValidators() public {
        bytes32 stage = hedera.SUPPLY_FINALIZED();
        Bridge.SupplyCheckpoint memory s = Bridge.SupplyCheckpoint(10, keccak256("block 10"), 5 * UNIT);
        Bridge.Certificate memory c = _certFor(hedera, stage, bytes32(0), keccak256(abi.encode(s)));
        uint256 start = vm.getBlockTimestamp();

        vm.warp(uint256(c.validUntil) + 1);
        vm.expectRevert(Bridge.InvalidCertificate.selector);
        hedera.reportRemoteSupply(s, c);
        vm.warp(start);

        c.epoch += 1;
        vm.expectRevert(Bridge.InvalidCertificate.selector);
        hedera.reportRemoteSupply(s, c);
        c.epoch -= 1;

        // After a rotation the old validators' certificate is void.
        vm.prank(admin);
        hedera.proposeValidators(_swapped());
        vm.warp(start + 2 days);
        hedera.activateValidators();
        c.validUntil = uint64(start + 30 days);
        vm.expectRevert(Bridge.InvalidCertificate.selector);
        hedera.reportRemoteSupply(s, c);
    }

    // ---------------------------------------------------------------- validators

    function testAValidatorProposalIsShownReplacedAndExpires() public {
        (Bridge.ValidatorConfig memory pending, uint48 readyAt, uint48 expiresAt) = hedera.getPendingValidators();
        assertEq(pending.groupA.length + pending.groupB.length + readyAt + expiresAt, 0);
        vm.expectRevert(Bridge.NoPendingValidators.selector);
        hedera.activateValidators();
        vm.prank(admin);
        vm.expectRevert(Bridge.NoPendingValidators.selector);
        hedera.cancelValidatorProposal();
        vm.prank(alice);
        vm.expectRevert(_missingRole(alice, guardianRole));
        hedera.cancelValidatorProposal();

        uint256 start = vm.getBlockTimestamp();
        vm.startPrank(admin);
        hedera.proposeValidators(_swapped());
        (pending, readyAt, expiresAt) = hedera.getPendingValidators();
        assertEq(pending.groupA[0], vm.addr(21));
        assertEq(pending.groupB[1], vm.addr(12));
        assertEq(pending.quorumA, 2);
        assertEq(readyAt, start + 2 days);
        assertEq(expiresAt, start + 9 days);
        // A second proposal withdraws the first and starts the wait again.
        vm.warp(start + 1 days);
        vm.expectEmit(address(hedera));
        emit Bridge.ValidatorProposalCancelled();
        hedera.proposeValidators(_swapped());
        vm.stopPrank();
        (, readyAt, expiresAt) = hedera.getPendingValidators();
        assertEq(readyAt, start + 3 days);

        // Left unused for a week, it can no longer be activated and is no longer shown.
        vm.warp(uint256(expiresAt) + 1);
        vm.expectRevert(abi.encodeWithSelector(Bridge.ProposalExpired.selector, expiresAt));
        hedera.activateValidators();
        (pending, readyAt, expiresAt) = hedera.getPendingValidators();
        assertEq(pending.groupA.length + readyAt + expiresAt, 0);

        (address[] memory groupA, address[] memory groupB) = hedera.validators();
        assertEq(groupA[0], vm.addr(11));
        assertEq(groupA[1], vm.addr(12));
        assertEq(groupB[0], vm.addr(21));
        assertEq(groupB[1], vm.addr(22));
        assertEq(hedera.validatorEpoch(), 1);
    }

    function testValidatorGroupsMustBeWellFormed() public {
        Bridge.ValidatorConfig[7] memory bad;
        for (uint256 i; i < bad.length; ++i) {
            bad[i] = _config();
        }
        bad[0].quorumA = 0;
        bad[1].quorumA = 3;
        bad[2].quorumB = 0;
        bad[3].quorumB = 3;
        bad[4].groupA[1] = address(0);
        // One validator in both groups could sign for both.
        bad[5].groupB[0] = bad[5].groupA[0];
        bad[6].groupB = new address[](33);
        for (uint256 i; i < 33; ++i) {
            bad[6].groupB[i] = vm.addr(100 + i);
        }

        vm.startPrank(admin);
        for (uint256 i; i < bad.length; ++i) {
            vm.expectRevert(Bridge.InvalidConfiguration.selector);
            hedera.proposeValidators(bad[i]);
        }
        vm.stopPrank();
        bad[6].groupA = bad[6].groupB;
        bad[6].groupB = _config().groupB;
        vm.prank(admin);
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        hedera.proposeValidators(bad[6]);
    }

    /// @dev No call can leave a validator marked that is in neither group. The installation checks it
    ///      all the same, so this test writes that state into storage directly.
    function testInstallationRefusesAValidatorThatIsMarkedAlready() public {
        address stray = vm.addr(31);
        stdstore.target(address(hedera)).sig("validatorGroup(address)").with_key(stray).checked_write(uint256(1));
        Bridge.ValidatorConfig memory next = _config();
        next.groupA[0] = stray;
        vm.prank(admin);
        hedera.proposeValidators(next);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        hedera.activateValidators();
        assertEq(hedera.validatorEpoch(), 1);
    }

    // ---------------------------------------------------------------- administrator

    function testAHandoverVoidsTheRotationAndTheOldGuardian() public {
        vm.startPrank(admin);
        hedera.proposeValidators(_swapped());
        hedera.beginDefaultAdminTransfer(bob);
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 2 days + 1);
        vm.expectEmit(address(hedera));
        emit Bridge.ProposalsInvalidated(1);
        vm.prank(bob);
        hedera.acceptDefaultAdminTransfer();

        assertEq(hedera.defaultAdmin(), bob);
        assertFalse(hedera.hasRole(guardianRole, admin));
        (, uint48 readyAt,) = hedera.getPendingValidators();
        assertEq(readyAt, 0);
        vm.expectRevert(Bridge.NoPendingValidators.selector);
        hedera.activateValidators();
        vm.prank(bob);
        vm.expectRevert(Bridge.NoPendingValidators.selector);
        hedera.cancelValidatorProposal();
        // The new administrator starts its own.
        vm.prank(bob);
        hedera.proposeValidators(_swapped());
        vm.warp(vm.getBlockTimestamp() + 2 days);
        hedera.activateValidators();
        assertEq(hedera.validatorEpoch(), 2);
    }

    function testAHandoverToItselfChangesNothing() public {
        vm.startPrank(admin);
        hedera.proposeValidators(_swapped());
        hedera.beginDefaultAdminTransfer(admin);
        vm.warp(vm.getBlockTimestamp() + 2 days + 1);
        hedera.acceptDefaultAdminTransfer();
        vm.stopPrank();

        assertEq(hedera.defaultAdmin(), admin);
        assertTrue(hedera.hasRole(guardianRole, admin));
        hedera.activateValidators();
        assertEq(hedera.validatorEpoch(), 2);
    }

    function testOnlyTheAdministratorsRenouncingVoidsTheRotation() public {
        vm.startPrank(admin);
        hedera.proposeValidators(_swapped());
        hedera.grantRole(guardianRole, alice);
        vm.stopPrank();
        // A guardian leaving, or anyone "renouncing" a role they never had, voids nothing.
        vm.prank(alice);
        hedera.renounceRole(guardianRole, alice);
        vm.prank(bob);
        hedera.renounceRole(bytes32(0), bob);
        (, uint48 readyAt,) = hedera.getPendingValidators();
        assertGt(readyAt, 0);

        vm.prank(admin);
        hedera.beginDefaultAdminTransfer(address(0));
        vm.warp(vm.getBlockTimestamp() + 2 days + 1);
        vm.prank(admin);
        hedera.renounceRole(bytes32(0), admin);
        assertEq(hedera.defaultAdmin(), address(0));
        vm.expectRevert(Bridge.NoPendingValidators.selector);
        hedera.activateValidators();
        assertEq(hedera.validatorEpoch(), 1);
    }

    function testTheHandoverDelayChangesOnlyAfterAWait() public {
        assertEq(hedera.defaultAdminDelay(), 2 days);
        vm.prank(alice);
        vm.expectRevert(_missingRole(alice, bytes32(0)));
        hedera.changeDefaultAdminDelay(1);

        vm.startPrank(admin);
        hedera.changeDefaultAdminDelay(5 days);
        assertEq(hedera.defaultAdminDelay(), 2 days);
        hedera.rollbackDefaultAdminDelay();
        vm.warp(vm.getBlockTimestamp() + 5 days + 1);
        assertEq(hedera.defaultAdminDelay(), 2 days);

        hedera.changeDefaultAdminDelay(5 days);
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 5 days + 1);
        assertEq(hedera.defaultAdminDelay(), 5 days);
    }

    function testRecoveryRefusesNothingAndNowhere() public {
        vm.startPrank(admin);
        vm.expectRevert(Bridge.InvalidAmount.selector);
        hedera.recoverExcess(address(0));
        vm.expectRevert(Bridge.InvalidAmount.selector);
        hedera.recoverExcess(address(hedera));
        vm.expectRevert(Bridge.InvalidParty.selector);
        hedera.recoverHbar(payable(address(0)));
        vm.expectRevert(Bridge.InvalidParty.selector);
        hedera.recoverHbar(payable(address(hedera)));
        vm.expectRevert(Bridge.InvalidAmount.selector);
        hedera.recoverHbar(payable(bob));
        vm.stopPrank();
    }

    function testEveryStepRunsOnlyOnTheChainTheBridgeWasDeployedOn() public {
        Bridge.Transfer memory t;
        Bridge.Receipt memory r;
        Bridge.Certificate memory c;
        vm.chainId(ETHEREUM);
        vm.expectRevert(Bridge.WrongChain.selector);
        hedera.registerTransfer(t, r, c);
        vm.expectRevert(Bridge.WrongChain.selector);
        hedera.activateValidators();
        vm.expectRevert(Bridge.WrongChain.selector);
        hedera.refundDeposit(bytes32(0));
    }
}
