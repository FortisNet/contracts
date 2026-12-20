// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {BridgeTestFixture} from "./helpers/BridgeTestFixture.sol";
import {InterledgerBridge as Bridge} from "../src/InterledgerBridge.sol";
import {FortisNetToken} from "../src/FortisNetToken.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

contract InterledgerBridgeTest is BridgeTestFixture {
    function testBurnTransferEmitsTheTokenBridgeBurnProvenance() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        _register(baseBridge, t);
        _process(ethBridge, id);

        vm.chainId(1);
        (, bytes32 receiptHash) = ethBridge.deposits(id);
        Bridge.Certificate memory c = _cert(ethBridge, ethBridge.AUTHORIZE_BURN(), id, receiptHash);
        // The token's provenance event and the bridge's own record carry the same transfer ID, so
        // the two logs reconcile one-to-one without correlating by transaction.
        vm.expectEmit(true, true, true, true, address(ethToken));
        emit FortisNetToken.BridgeBurn(id, address(ethBridge), 8453, uint128(100 * UNIT));
        vm.expectEmit(true, false, false, true, address(ethBridge));
        emit Bridge.TransferBurned(id, 100 * UNIT, 900 * UNIT, receiptHash);
        ethBridge.burnTransfer(id, SECRET, c);

        assertEq(ethToken.totalSupply(), 900 * UNIT);
        _assertConservation();
    }

    /// @dev `burnForBridge` is gated on the token's `BRIDGE_MINTER_ROLE`, so clearing the minter on
    ///      the source token stops outbound burns as well as inbound mints. The token revert rolls the
    ///      bridge state back, the deposit stays `Processing`, and once `burnBefore` passes the
    ///      transfer is cancellable and refunded: it fails towards a refund, not a stranded burn.
    function testClearingTheSourceBridgeMinterBlocksBurnAndLeavesTheTransferRefundable() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        _register(baseBridge, t);
        _process(ethBridge, id);

        vm.chainId(1);
        ethToken.clearBridgeMinter();
        (, bytes32 receiptHash) = ethBridge.deposits(id);
        Bridge.Certificate memory c = _cert(ethBridge, ethBridge.AUTHORIZE_BURN(), id, receiptHash);
        bytes32 minterRole = ethToken.BRIDGE_MINTER_ROLE();
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, address(ethBridge), minterRole
            )
        );
        ethBridge.burnTransfer(id, SECRET, c);

        (Bridge.DepositStatus status,) = ethBridge.deposits(id);
        assertEq(uint256(status), uint256(Bridge.DepositStatus.Processing));
        assertEq(ethBridge.totalLocked(), 100 * UNIT);
        assertEq(ethBridge.totalBurned(), 0);
        assertEq(ethToken.totalSupply(), 1000 * UNIT);

        vm.warp(t.burnBefore);
        ethBridge.cancelProcessing(id);
        assertEq(ethToken.balanceOf(alice), 1000 * UNIT);
        assertEq(ethBridge.totalLocked(), 0);
        _assertConservation();
    }

    function testBurnReceiptLogIndexOverflowCannotMintAndCanRetry() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        _register(baseBridge, t);
        _process(ethBridge, id);
        _burn(ethBridge, id);
        vm.chainId(8453);
        Bridge.BurnEvidence memory evidence = _evidence(900 * UNIT);
        evidence.receipt.index = uint256(type(uint32).max) + 1;
        Bridge.Certificate memory c =
            _cert(baseBridge, baseBridge.BURN_FINALIZED(), id, keccak256(abi.encode(evidence)));
        vm.expectRevert(
            abi.encodeWithSelector(SafeCast.SafeCastOverflowedUintDowncast.selector, uint8(32), evidence.receipt.index)
        );
        baseBridge.mintFromBurn(t, evidence, c);
        Bridge.Registry memory registry = baseBridge.getRegistry(id);
        assertEq(uint256(registry.status), uint256(Bridge.RegistryStatus.AwaitingBurn));
        assertEq(registry.burnEvidence.receipt.transactionReference, bytes32(0));
        assertEq(baseBridge.totalMinted(), 0);
        assertEq(baseToken.totalSupply(), 0);

        _mint(baseBridge, t);
        assertEq(baseToken.balanceOf(alice), 100 * UNIT);
        _assertConservation();
    }

    function testFullBurnMintAndReceiptBinding() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        _register(baseBridge, t);
        assertEq(baseToken.totalSupply(), 0);
        _process(ethBridge, id);
        (Bridge.DepositStatus state, bytes32 binding) = ethBridge.deposits(id);
        assertEq(uint256(state), uint256(Bridge.DepositStatus.Processing));
        assertEq(binding, keccak256(abi.encode(_receipt(2))));
        _burn(ethBridge, id);
        assertEq(ethToken.totalSupply(), 900 * UNIT);
        assertEq(ethBridge.totalLocked(), 0);
        _mint(baseBridge, t);
        assertEq(baseToken.balanceOf(alice), 100 * UNIT);
        Bridge.Registry memory registry = baseBridge.getRegistry(id);
        assertEq(uint256(registry.status), uint256(Bridge.RegistryStatus.Minted));
        assertEq(registry.lockReceipt.transactionReference, _receipt(1).transactionReference);
        assertEq(registry.burnEvidence.receipt.transactionReference, _receipt(3).transactionReference);
        assertEq(registry.burnEvidence.supplyAfterBurn, 900 * UNIT);
        _assertConservation();
    }

    function testBridgeWorksInBothDirections() public {
        Bridge.Transfer memory outgoing = _lock(100 * UNIT);
        _complete(ethBridge, baseBridge, outgoing);
        vm.chainId(8453);
        Bridge.Transfer memory incoming = _lockOn(baseBridge, baseToken, 60 * UNIT, alice);
        _complete(baseBridge, ethBridge, incoming);
        assertEq(ethToken.balanceOf(alice), 960 * UNIT);
        assertEq(baseToken.balanceOf(alice), 40 * UNIT);
        _assertConservation();
    }

    function testRecipientCannotBeChangedAndRelayerCannotRedirect() public {
        Bridge.Transfer memory t = _lockOn(ethBridge, ethToken, 100 * UNIT, bob);
        bytes32 id = ethBridge.computeTransferId(t);
        _register(baseBridge, t);
        _process(ethBridge, id);
        _burn(ethBridge, id);
        vm.chainId(8453);
        Bridge.BurnEvidence memory evidence = _evidence(900 * UNIT);
        Bridge.Certificate memory c =
            _cert(baseBridge, baseBridge.BURN_FINALIZED(), id, keccak256(abi.encode(evidence)));
        Bridge.Transfer memory forged = t;
        forged.recipient = _party(alice);
        vm.expectRevert(Bridge.InvalidState.selector);
        baseBridge.mintFromBurn(forged, evidence, c);
        t.recipient = _party(bob);
        vm.prank(address(0xBAD));
        baseBridge.mintFromBurn(t, evidence, c);
        assertEq(baseToken.balanceOf(bob), 100 * UNIT);
        assertEq(baseToken.balanceOf(address(0xBAD)), 0);
    }

    function testMintRequiresBothGroupsAndNotJustBurnOperator() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        _register(baseBridge, t);
        bytes32 id = ethBridge.computeTransferId(t);
        Bridge.BurnEvidence memory evidence = _evidence(900 * UNIT);
        Bridge.Certificate memory c =
            _cert(baseBridge, baseBridge.BURN_FINALIZED(), id, keccak256(abi.encode(evidence)));
        c.signaturesA = new bytes[](0);
        vm.expectRevert(Bridge.InvalidCertificate.selector);
        baseBridge.mintFromBurn(t, evidence, c);
        c = _cert(baseBridge, baseBridge.BURN_FINALIZED(), id, keccak256(abi.encode(evidence)));
        c.signaturesB = new bytes[](0);
        vm.expectRevert(Bridge.InvalidCertificate.selector);
        baseBridge.mintFromBurn(t, evidence, c);
        assertEq(baseToken.totalSupply(), 0);
    }

    function testLockSignaturesCannotAuthorizeMint() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        _register(baseBridge, t);
        Bridge.BurnEvidence memory evidence = _evidence(900 * UNIT);
        Bridge.Certificate memory c = _cert(
            baseBridge, baseBridge.LOCK_FINALIZED(), ethBridge.computeTransferId(t), keccak256(abi.encode(evidence))
        );
        vm.expectRevert(Bridge.InvalidSignature.selector);
        baseBridge.mintFromBurn(t, evidence, c);
    }

    function testBurnAuthorizationCannotAuthorizeMint() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        _register(baseBridge, t);
        Bridge.BurnEvidence memory evidence = _evidence(900 * UNIT);
        Bridge.Certificate memory c = _cert(
            baseBridge, baseBridge.AUTHORIZE_BURN(), ethBridge.computeTransferId(t), keccak256(abi.encode(evidence))
        );
        vm.expectRevert(Bridge.InvalidSignature.selector);
        baseBridge.mintFromBurn(t, evidence, c);
    }

    function testWrongDomainAndTamperedReceiptAreRejected() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        Bridge.Receipt memory r = _receipt(1);
        Bridge.Certificate memory wrongDomain =
            _cert(ethBridge, ethBridge.LOCK_FINALIZED(), id, keccak256(abi.encode(r)));
        vm.chainId(8453);
        vm.expectRevert(Bridge.InvalidSignature.selector);
        baseBridge.registerTransfer(t, r, wrongDomain);
        Bridge.Certificate memory c = _cert(baseBridge, baseBridge.LOCK_FINALIZED(), id, keccak256(abi.encode(r)));
        r.index++;
        vm.expectRevert(Bridge.InvalidSignature.selector);
        baseBridge.registerTransfer(t, r, c);
    }

    function testDuplicateAndUnsortedSignaturesRejected() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        vm.chainId(8453);
        Bridge.Receipt memory r = _receipt(1);
        Bridge.Certificate memory c =
            _cert(baseBridge, baseBridge.LOCK_FINALIZED(), baseBridge.computeTransferId(t), keccak256(abi.encode(r)));
        (c.signaturesA[0], c.signaturesA[1]) = (c.signaturesA[1], c.signaturesA[0]);
        vm.expectRevert(Bridge.InvalidSignature.selector);
        baseBridge.registerTransfer(t, r, c);
        c.signaturesA[1] = c.signaturesA[0];
        vm.expectRevert(Bridge.InvalidSignature.selector);
        baseBridge.registerTransfer(t, r, c);
    }

    function testGroupsCannotSubstituteForEachOther() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        vm.chainId(8453);
        Bridge.Receipt memory r = _receipt(1);
        Bridge.Certificate memory c =
            _cert(baseBridge, baseBridge.LOCK_FINALIZED(), baseBridge.computeTransferId(t), keccak256(abi.encode(r)));
        c.signaturesA = c.signaturesB;
        vm.expectRevert(Bridge.InvalidSignature.selector);
        baseBridge.registerTransfer(t, r, c);
    }

    function testProcessingNeedsAuthenticatedRegistry() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        Bridge.Receipt memory r = _receipt(2);
        Bridge.Certificate memory c = _cert(ethBridge, ethBridge.LOCK_FINALIZED(), id, keccak256(abi.encode(r)));
        vm.expectRevert(Bridge.InvalidSignature.selector);
        ethBridge.markProcessing(id, r, c);
    }

    function testBurnRequiresProcessingSecretAndGroupB() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        Bridge.Certificate memory c =
            _cert(ethBridge, ethBridge.AUTHORIZE_BURN(), id, keccak256(abi.encode(_receipt(2))));
        vm.expectRevert(Bridge.InvalidState.selector);
        ethBridge.burnTransfer(id, SECRET, c);
        _register(baseBridge, t);
        _process(ethBridge, id);
        vm.expectRevert(Bridge.InvalidPreimage.selector);
        ethBridge.burnTransfer(id, bytes32(uint256(123)), c);
        c.signaturesB = c.signaturesA;
        vm.expectRevert(Bridge.InvalidSignature.selector);
        ethBridge.burnTransfer(id, SECRET, c);
    }

    function testProcessingBlocksOrdinaryRefund() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        _register(baseBridge, t);
        _process(ethBridge, id);
        vm.warp(t.refundAfter);
        vm.expectRevert(Bridge.InvalidState.selector);
        ethBridge.refundDeposit(id);
        vm.expectRevert(Bridge.InvalidDeadline.selector);
        ethBridge.cancelProcessing(id);
    }

    function testRefundWinsAtExactDeadlineAndCannotProcessAfterwards() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        Bridge.Receipt memory r = _receipt(2);
        Bridge.Certificate memory c = _cert(ethBridge, ethBridge.REGISTRY_FINALIZED(), id, keccak256(abi.encode(r)));
        vm.expectRevert(Bridge.InvalidDeadline.selector);
        ethBridge.refundDeposit(id);
        vm.warp(t.refundAfter);
        vm.expectRevert(Bridge.InvalidDeadline.selector);
        ethBridge.markProcessing(id, r, c);
        vm.prank(bob);
        ethBridge.refundDeposit(id);
        assertEq(ethToken.balanceOf(alice), 1000 * UNIT);
        assertEq(ethToken.balanceOf(bob), 0);
        vm.expectRevert(Bridge.InvalidState.selector);
        ethBridge.markProcessing(id, r, c);
        vm.expectRevert(Bridge.InvalidState.selector);
        ethBridge.refundDeposit(id);
    }

    function testCancellationWinsAtBurnDeadlineAndMirrorsRegistry() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        _register(baseBridge, t);
        _process(ethBridge, id);
        vm.warp(t.burnBefore);
        Bridge.Certificate memory c =
            _cert(ethBridge, ethBridge.AUTHORIZE_BURN(), id, keccak256(abi.encode(_receipt(2))));
        vm.expectRevert(Bridge.InvalidDeadline.selector);
        ethBridge.burnTransfer(id, SECRET, c);
        ethBridge.cancelProcessing(id);
        vm.expectRevert(Bridge.InvalidState.selector);
        ethBridge.burnTransfer(id, SECRET, c);
        assertEq(ethToken.balanceOf(alice), 1000 * UNIT);
        vm.chainId(8453);
        Bridge.Receipt memory receipt = _receipt(4);
        c = _cert(baseBridge, baseBridge.REFUND_FINALIZED(), id, keccak256(abi.encode(receipt)));
        baseBridge.cancelRegistration(t, receipt, c);
        assertEq(uint256(baseBridge.getRegistry(id).status), uint256(Bridge.RegistryStatus.Cancelled));
        Bridge.BurnEvidence memory evidence = _evidence(900 * UNIT);
        c = _cert(baseBridge, baseBridge.BURN_FINALIZED(), id, keccak256(abi.encode(evidence)));
        vm.expectRevert(Bridge.InvalidState.selector);
        baseBridge.mintFromBurn(t, evidence, c);
        _assertConservation();
    }

    function testBurnJustBeforeDeadlineCannotBeRefundedAndCanMintMuchLater() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        _register(baseBridge, t);
        _process(ethBridge, id);
        vm.warp(t.burnBefore - 1);
        _burn(ethBridge, id);
        vm.warp(t.burnBefore + 365 days);
        vm.expectRevert(Bridge.InvalidState.selector);
        ethBridge.cancelProcessing(id);
        vm.expectRevert(Bridge.InvalidState.selector);
        ethBridge.refundDeposit(id);
        _mint(baseBridge, t);
        _assertConservation();
    }

    function testBurnFailureRollsBackStatusAndCounters() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        _register(baseBridge, t);
        _process(ethBridge, id);
        Bridge.Certificate memory c =
            _cert(ethBridge, ethBridge.AUTHORIZE_BURN(), id, keccak256(abi.encode(_receipt(2))));
        vm.mockCallRevert(address(ethToken), abi.encodeWithSelector(FortisNetToken.burnForBridge.selector), "");
        vm.expectRevert();
        ethBridge.burnTransfer(id, SECRET, c);
        (Bridge.DepositStatus state,) = ethBridge.deposits(id);
        assertEq(uint256(state), uint256(Bridge.DepositStatus.Processing));
        assertEq(ethBridge.totalLocked(), 100 * UNIT);
        assertEq(ethBridge.totalBurned(), 0);
        vm.clearMockedCalls();
        ethBridge.burnTransfer(id, SECRET, c);
        _assertConservation();
    }

    function testMintFailureCanRetryAfterCertificateExpiryAndValidatorRotation() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        _register(baseBridge, t);
        _process(ethBridge, id);
        _burn(ethBridge, id);
        vm.chainId(8453);
        Bridge.BurnEvidence memory evidence = _evidence(900 * UNIT);
        Bridge.Certificate memory c =
            _cert(baseBridge, baseBridge.BURN_FINALIZED(), id, keccak256(abi.encode(evidence)));
        baseToken.pauseBridge();
        vm.expectRevert();
        baseBridge.mintFromBurn(t, evidence, c);
        assertEq(uint256(baseBridge.getRegistry(id).status), uint256(Bridge.RegistryStatus.AwaitingBurn));
        assertEq(baseBridge.totalMinted(), 0);
        baseToken.unpauseBridge();
        vm.warp(c.validUntil + 1);
        vm.expectRevert(Bridge.InvalidCertificate.selector);
        baseBridge.mintFromBurn(t, evidence, c);
        _rotateValidators(baseBridge, _config());
        vm.expectRevert(Bridge.InvalidCertificate.selector);
        baseBridge.mintFromBurn(t, evidence, c);
        _mint(baseBridge, t);
        c = _cert(baseBridge, baseBridge.BURN_FINALIZED(), id, keccak256(abi.encode(evidence)));
        vm.expectRevert(Bridge.InvalidState.selector);
        baseBridge.mintFromBurn(t, evidence, c);
        _assertConservation();
    }

    function testReplayRejectedForRegisterProcessBurnAndMint() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        _register(baseBridge, t);
        Bridge.Receipt memory r = _receipt(1);
        Bridge.Certificate memory c = _cert(baseBridge, baseBridge.LOCK_FINALIZED(), id, keccak256(abi.encode(r)));
        vm.expectRevert(Bridge.InvalidState.selector);
        baseBridge.registerTransfer(t, r, c);
        _process(ethBridge, id);
        r = _receipt(2);
        c = _cert(ethBridge, ethBridge.REGISTRY_FINALIZED(), id, keccak256(abi.encode(r)));
        vm.expectRevert(Bridge.InvalidState.selector);
        ethBridge.markProcessing(id, r, c);
        _burn(ethBridge, id);
        c = _cert(ethBridge, ethBridge.AUTHORIZE_BURN(), id, keccak256(abi.encode(r)));
        vm.expectRevert(Bridge.InvalidState.selector);
        ethBridge.burnTransfer(id, SECRET, c);
        _mint(baseBridge, t);
        Bridge.BurnEvidence memory evidence = _evidence(900 * UNIT);
        c = _cert(baseBridge, baseBridge.BURN_FINALIZED(), id, keccak256(abi.encode(evidence)));
        vm.expectRevert(Bridge.InvalidState.selector);
        baseBridge.mintFromBurn(t, evidence, c);
    }

    function testValidatorSetsMustBeDisjointBoundedAndNonzeroQuorum() public {
        Bridge.ValidatorConfig memory config = _config();
        config.groupB[0] = config.groupA[0];
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        ethBridge.proposeValidators(config);
        config = _config();
        config.quorumA = 0;
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        ethBridge.proposeValidators(config);
        config = _config();
        config.groupA[1] = config.groupA[0];
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        ethBridge.proposeValidators(config);
        config = _config();
        config.groupB[2] = address(0);
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        ethBridge.proposeValidators(config);
        assertEq(ethBridge.validatorEpoch(), 1);
    }

    function testRotationRevokesOldCertificatesEvenIfKeysUnchanged() public {
        // Propose first and lock afterwards, so the transfer's deadlines are still open once the
        // rotation can be activated.
        vm.chainId(8453);
        baseBridge.proposeValidators(_config());
        vm.warp(block.timestamp + baseBridge.CONFIG_DELAY());

        Bridge.Transfer memory t = _lock(100 * UNIT);
        vm.chainId(8453);
        Bridge.Receipt memory r = _receipt(1);
        Bridge.Certificate memory c =
            _cert(baseBridge, baseBridge.LOCK_FINALIZED(), baseBridge.computeTransferId(t), keccak256(abi.encode(r)));
        baseBridge.activateValidators();
        vm.expectRevert(Bridge.InvalidCertificate.selector);
        baseBridge.registerTransfer(t, r, c);
        _register(baseBridge, t);
    }

    // ------------------------------------------------------------------
    // DELAYED VALIDATOR ROTATION
    // ------------------------------------------------------------------

    function testValidatorRotationWaitsTheDelayAndAnyoneCanActivateIt() public {
        assertEq(ethBridge.CONFIG_DELAY(), 2 days);
        Bridge.ValidatorConfig memory config = _config();
        uint48 readyAt = uint48(block.timestamp) + ethBridge.CONFIG_DELAY();
        ethBridge.proposeValidators(config);
        (, uint48 pendingReadyAt, uint48 expiresAt) = ethBridge.getPendingValidators();
        assertEq(pendingReadyAt, readyAt);
        assertEq(expiresAt, readyAt + ethBridge.PROPOSAL_WINDOW());

        vm.warp(readyAt - 1);
        vm.expectRevert(abi.encodeWithSelector(Bridge.ProposalNotReady.selector, readyAt));
        ethBridge.activateValidators();
        assertEq(ethBridge.validatorEpoch(), 1, "nothing changes during the delay");

        vm.warp(readyAt);
        vm.prank(makeAddr("anyone"));
        ethBridge.activateValidators();
        assertEq(ethBridge.validatorEpoch(), 2);
        vm.expectRevert(Bridge.NoPendingValidators.selector);
        ethBridge.activateValidators();
    }

    function testGuardianCanCancelARotationButDoNothingElse() public {
        address guardian = makeAddr("guardian");
        ethBridge.grantRole(ethBridge.GUARDIAN_ROLE(), guardian);
        ethBridge.proposeValidators(_config());

        vm.prank(guardian);
        ethBridge.cancelValidatorProposal();
        vm.warp(block.timestamp + ethBridge.CONFIG_DELAY());
        vm.expectRevert(Bridge.NoPendingValidators.selector);
        ethBridge.activateValidators();

        Bridge.ValidatorConfig memory config = _config();
        bytes32 adminRole = ethBridge.DEFAULT_ADMIN_ROLE();
        vm.prank(guardian);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, guardian, adminRole)
        );
        ethBridge.proposeValidators(config);

        address stranger = makeAddr("stranger");
        bytes32 guardianRole = ethBridge.GUARDIAN_ROLE();
        ethBridge.proposeValidators(config);
        vm.prank(stranger);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, guardianRole)
        );
        ethBridge.cancelValidatorProposal();
    }

    function testRotationExpiresAfterItsWindow() public {
        ethBridge.proposeValidators(_config());
        uint48 expiresAt = uint48(block.timestamp) + ethBridge.CONFIG_DELAY() + ethBridge.PROPOSAL_WINDOW();
        vm.warp(expiresAt + 1);
        vm.expectRevert(abi.encodeWithSelector(Bridge.ProposalExpired.selector, expiresAt));
        ethBridge.activateValidators();
        (, uint48 readyAt,) = ethBridge.getPendingValidators();
        assertEq(readyAt, 0, "an expired proposal is not reported as pending");
    }

    function testRotationDiesWithTheAdministratorThatProposedIt() public {
        ethBridge.proposeValidators(_config());
        address successor = makeAddr("successor");
        ethBridge.beginDefaultAdminTransfer(successor);
        (, uint48 schedule) = ethBridge.pendingDefaultAdmin();
        vm.warp(uint256(schedule) + 1);
        bytes32 guardianRole = ethBridge.GUARDIAN_ROLE();
        assertTrue(ethBridge.hasRole(guardianRole, address(this)), "bootstrapped on the deploying admin");
        vm.prank(successor);
        ethBridge.acceptDefaultAdminTransfer();

        vm.expectRevert(Bridge.NoPendingValidators.selector);
        ethBridge.activateValidators();
        // The outgoing administrator keeps no veto over its successor's rotations.
        assertFalse(ethBridge.hasRole(guardianRole, address(this)), "outgoing admin kept GUARDIAN_ROLE");
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, address(this), guardianRole
            )
        );
        ethBridge.cancelValidatorProposal();

        // A stranger "renouncing" the admin role it does not hold must not void anything.
        vm.prank(successor);
        ethBridge.proposeValidators(_config());
        address stranger = makeAddr("stranger");
        bytes32 adminRole = ethBridge.DEFAULT_ADMIN_ROLE();
        vm.prank(stranger);
        ethBridge.renounceRole(adminRole, stranger);
        vm.warp(block.timestamp + ethBridge.CONFIG_DELAY());
        ethBridge.activateValidators();
        assertEq(ethBridge.validatorEpoch(), 2);
    }

    function testCounterpartCannotBeChangedAndOracleCannotAdminister() public {
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        ethBridge.setCounterpart(_party(bob), _party(address(baseToken)));
        Bridge.ValidatorConfig memory config = _config();
        vm.prank(vm.addr(11));
        vm.expectRevert();
        ethBridge.proposeValidators(config);
        vm.chainId(8453);
        vm.expectRevert(Bridge.WrongChain.selector);
        ethBridge.refundDeposit(bytes32(0));
    }

    /// @dev The appointed bridge holds `FEE_EXEMPT_ROLE` by office, so the lock leg is not taxed and the
    ///      destination bridge fee is the only charge a bridging user pays.
    function testAppointedBridgeIsFeeExemptSoTheBridgeFeeIsTheOnlyCharge() public {
        ethToken.setTreasury(bob);
        ethToken.setTransferFee(200);
        assertTrue(ethToken.hasRole(ethToken.FEE_EXEMPT_ROLE(), address(ethBridge)));
        Bridge.Transfer memory t = _lockOnMinimum(ethBridge, ethToken, 100 * UNIT, 100 * UNIT, alice);
        assertEq(t.amount, 100 * UNIT, "lock leg is fee-free for the appointed bridge");
        assertEq(ethToken.balanceOf(bob), 0);
        vm.chainId(8453);
        baseToken.setTreasury(bob);
        baseToken.setBridgeFee(200);
        _complete(ethBridge, baseBridge, t);
        assertEq(baseToken.balanceOf(alice), 98 * UNIT);
        assertEq(baseToken.balanceOf(bob), 2 * UNIT);
        assertEq(baseToken.totalSupply(), 100 * UNIT);
        _assertConservation();
    }

    /// @dev Only the appointed minter is exempt. A bridge that is not, for instance one awaiting
    ///      appointment or one that has been replaced, is an ordinary transfer party: it commits to
    ///      what it actually received on lock and the depositor is taxed again on refund.
    function testUnappointedBridgeIsChargedOnLockAndOnRefund() public {
        ethToken.setTreasury(bob);
        ethToken.setTransferFee(200);
        ethToken.clearBridgeMinter();
        assertFalse(ethToken.hasRole(ethToken.FEE_EXEMPT_ROLE(), address(ethBridge)));

        Bridge.Transfer memory t = _lockOnMinimum(ethBridge, ethToken, 100 * UNIT, 98 * UNIT, alice);
        assertEq(t.amount, 98 * UNIT, "the bridge commits to what it actually received");
        assertEq(ethToken.balanceOf(bob), 2 * UNIT);

        bytes32 id = ethBridge.computeTransferId(t);
        vm.warp(t.refundAfter);
        ethBridge.refundDeposit(id);
        // 2% again on the way back: 98 becomes 96.04, and the treasury keeps 3.96 of the original 100.
        assertEq(ethToken.balanceOf(alice), 900 * UNIT + 96_040_000);
        assertEq(ethToken.balanceOf(bob), 3_960_000);
        assertEq(ethToken.balanceOf(address(ethBridge)), 0);
        assertEq(ethBridge.totalLocked(), 0);
        _assertConservation();
    }

    function testMinimumRecipientAmountProtectsAgainstBridgeFeeChanges() public {
        Bridge.Transfer memory t =
            _lockOnMinimumAndRecipient(ethBridge, ethToken, 100 * UNIT, 100 * UNIT, 99 * UNIT, alice);
        bytes32 id = ethBridge.computeTransferId(t);
        _register(baseBridge, t);
        _process(ethBridge, id);
        _burn(ethBridge, id);

        vm.chainId(8453);
        baseToken.setTreasury(bob);
        baseToken.setBridgeFee(200);
        Bridge.BurnEvidence memory evidence = _evidence(ethToken.totalSupply());
        Bridge.Certificate memory certificate =
            _cert(baseBridge, baseBridge.BURN_FINALIZED(), id, keccak256(abi.encode(evidence)));

        vm.expectPartialRevert(FortisNetToken.MinimumRecipientAmountNotMet.selector);
        baseBridge.mintFromBurn(t, evidence, certificate);

        baseToken.setBridgeFee(100);
        baseBridge.mintFromBurn(t, evidence, certificate);
        assertEq(baseToken.balanceOf(alice), 99 * UNIT);
    }

    function testMinimumReceivedProtectsAgainstSourceFeeChanges() public {
        ethToken.setTreasury(bob);
        ethToken.setTransferFee(200);
        // The appointed bridge is fee-exempt, so the fee can only bite a bridge that is not the minter.
        ethToken.clearBridgeMinter();
        vm.startPrank(alice);
        ethToken.approve(address(ethBridge), 100 * UNIT);
        bytes32 hashlock = sha256(abi.encodePacked(SECRET));
        uint64 refundAfter = uint64(block.timestamp) + 2800;
        vm.expectRevert(Bridge.InvalidAmount.selector);
        ethBridge.lockForBridge(_party(alice), 100 * UNIT, 100 * UNIT, 0, hashlock, refundAfter, refundAfter + 3600);
        vm.stopPrank();
        assertEq(ethToken.balanceOf(alice), 1000 * UNIT);
        assertEq(ethBridge.nonce(), 0);
    }

    function testTransferIdentityCommitsToEveryField() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes memory encoded = abi.encode(t);
        bytes32 id = ethBridge.computeTransferId(t);
        // Every Transfer field occupies exactly one ABI word.
        for (uint256 i; i < 14; ++i) {
            bytes memory changed = abi.encode(t);
            changed[i * 32 + 31] = bytes1(uint8(changed[i * 32 + 31]) ^ 1);
            Bridge.Transfer memory other = abi.decode(changed, (Bridge.Transfer));
            assertTrue(ethBridge.computeTransferId(other) != id);
        }
        assertEq(encoded.length, 14 * 32);
        assertEq(id, baseBridge.computeTransferId(t));
        Bridge.Transfer memory second = _lock(100 * UNIT);
        assertTrue(id != ethBridge.computeTransferId(second));
    }

    function testWrongRouteAndMissingReceiptRejected() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        vm.chainId(8453);
        Bridge.Receipt memory r = _receipt(1);
        Bridge.Certificate memory c =
            _cert(baseBridge, baseBridge.LOCK_FINALIZED(), baseBridge.computeTransferId(t), keccak256(abi.encode(r)));
        t.sourceToken = _party(bob);
        vm.expectRevert(Bridge.InvalidTransfer.selector);
        baseBridge.registerTransfer(t, r, c);
        t.sourceToken = _party(address(ethToken));
        r.transactionReference = bytes32(0);
        vm.expectRevert(Bridge.InvalidReceipt.selector);
        baseBridge.registerTransfer(t, r, c);
        r = _receipt(1);
        vm.warp(t.refundAfter);
        vm.expectRevert(Bridge.InvalidDeadline.selector);
        baseBridge.registerTransfer(t, r, c);
    }

    function testIncomingTransferRejectsMinimumRecipientAboveAmount() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        t.minimumRecipientAmount = t.amount + 1;
        vm.chainId(8453);
        Bridge.Receipt memory r = _receipt(1);
        Bridge.Certificate memory c =
            _cert(baseBridge, baseBridge.LOCK_FINALIZED(), baseBridge.computeTransferId(t), keccak256(abi.encode(r)));
        vm.expectRevert(Bridge.InvalidTransfer.selector);
        baseBridge.registerTransfer(t, r, c);
    }

    function testSupplyCheckpointsRequireBothGroupsAndCannotGoBackwards() public {
        vm.chainId(8453);
        Bridge.SupplyCheckpoint memory cp = Bridge.SupplyCheckpoint(500, keccak256("finalized block"), 900 * UNIT);
        Bridge.Certificate memory c =
            _cert(baseBridge, baseBridge.SUPPLY_FINALIZED(), bytes32(0), keccak256(abi.encode(cp)));
        bytes[] memory originalA = c.signaturesA;
        c.signaturesA = new bytes[](0);
        vm.expectRevert(Bridge.InvalidCertificate.selector);
        baseBridge.reportRemoteSupply(cp, c);
        c.signaturesA = originalA;
        baseBridge.reportRemoteSupply(cp, c);
        (uint256 height,, uint256 supply) = baseBridge.remoteSupply();
        assertEq(height, 500);
        assertEq(supply, 900 * UNIT);
        assertEq(baseToken.totalSupply(), 0);
        vm.expectRevert(Bridge.InvalidReceipt.selector);
        baseBridge.reportRemoteSupply(cp, c);
        cp.blockNumber--;
        c = _cert(baseBridge, baseBridge.SUPPLY_FINALIZED(), bytes32(0), keccak256(abi.encode(cp)));
        vm.expectRevert(Bridge.InvalidReceipt.selector);
        baseBridge.reportRemoteSupply(cp, c);
    }

    function testMintWithoutRegistrationAndChangedAmountAreRejected() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        vm.chainId(8453);
        Bridge.BurnEvidence memory evidence = _evidence(900 * UNIT);
        Bridge.Certificate memory c =
            _cert(baseBridge, baseBridge.BURN_FINALIZED(), id, keccak256(abi.encode(evidence)));
        vm.expectRevert(Bridge.InvalidState.selector);
        baseBridge.mintFromBurn(t, evidence, c);
        _register(baseBridge, t);
        t.amount++;
        vm.expectRevert(Bridge.InvalidState.selector);
        baseBridge.mintFromBurn(t, evidence, c);
        assertEq(baseToken.totalSupply(), 0);
    }

    function testMintCapFailurePreservesRetry() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        _register(baseBridge, t);
        _process(ethBridge, id);
        _burn(ethBridge, id);
        vm.chainId(8453);
        // A full genesis supply on this chain exhausts the local cap independently of bridge supply.
        deal(address(baseToken), address(this), baseToken.MAX_SUPPLY(), true);
        Bridge.BurnEvidence memory evidence = _evidence(900 * UNIT);
        Bridge.Certificate memory c =
            _cert(baseBridge, baseBridge.BURN_FINALIZED(), id, keccak256(abi.encode(evidence)));
        vm.expectRevert();
        baseBridge.mintFromBurn(t, evidence, c);
        assertEq(uint256(baseBridge.getRegistry(id).status), uint256(Bridge.RegistryStatus.AwaitingBurn));
        assertEq(baseBridge.totalMinted(), 0);
        baseToken.burn(baseToken.MAX_SUPPLY());
        baseBridge.mintFromBurn(t, evidence, c);
        _assertConservation();
    }

    function testRefundTokenFailureRollsBackAndCanRetry() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        vm.warp(t.refundAfter);
        vm.mockCallRevert(address(ethToken), abi.encodeWithSelector(IERC20.transfer.selector), "");
        vm.expectRevert();
        ethBridge.refundDeposit(id);
        (Bridge.DepositStatus status,) = ethBridge.deposits(id);
        assertEq(uint256(status), uint256(Bridge.DepositStatus.Locked));
        assertEq(ethBridge.totalLocked(), 100 * UNIT);
        assertEq(ethBridge.totalRefunded(), 0);
        vm.clearMockedCalls();
        ethBridge.refundDeposit(id);
        assertEq(ethToken.balanceOf(alice), 1000 * UNIT);
    }

    function testExpiredCertificateRejectedBeforeLockRefundDeadline() public {
        Bridge.Transfer memory t = _lock(100 * UNIT);
        vm.chainId(8453);
        Bridge.Receipt memory receipt = _receipt(1);
        bytes32 id = baseBridge.computeTransferId(t);
        Bridge.Certificate memory c = _cert(baseBridge, baseBridge.LOCK_FINALIZED(), id, keccak256(abi.encode(receipt)));
        c.validUntil = uint64(block.timestamp);
        bytes32 digest = baseBridge.attestationDigest(
            baseBridge.LOCK_FINALIZED(), id, keccak256(abi.encode(receipt)), c.epoch, c.validUntil
        );
        c.signaturesA = _signGroup(digest, 11, 12);
        vm.warp(block.timestamp + 1);
        vm.expectRevert(Bridge.InvalidCertificate.selector);
        baseBridge.registerTransfer(t, receipt, c);
        _register(baseBridge, t);
    }

    function testFuzzSupplyConservation(uint96 rawAmount, uint8 outcome, uint32 delay) public {
        uint256 amount = bound(rawAmount, 1, 1000 * UNIT);
        Bridge.Transfer memory t = _lock(amount);
        bytes32 id = ethBridge.computeTransferId(t);
        _assertConservation();
        if (outcome % 3 == 0) {
            vm.warp(t.refundAfter);
            ethBridge.refundDeposit(id);
        } else {
            _register(baseBridge, t);
            _process(ethBridge, id);
            if (outcome % 3 == 1) {
                vm.warp(t.burnBefore);
                ethBridge.cancelProcessing(id);
            } else {
                _burn(ethBridge, id);
                _assertConservation();
                vm.warp(uint256(t.burnBefore) + delay);
                _mint(baseBridge, t);
            }
        }
        assertEq(ethBridge.totalLocked(), 0);
        assertEq(ethToken.balanceOf(address(ethBridge)), 0);
        _assertConservation();
    }
}
