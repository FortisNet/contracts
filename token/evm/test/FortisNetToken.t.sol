// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Test, Vm} from "forge-std/Test.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {IAccessControlDefaultAdminRules} from
    "@openzeppelin/contracts/access/extensions/IAccessControlDefaultAdminRules.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {FortisNetToken} from "../src/FortisNetToken.sol";
import {TokenConfig} from "./helpers/TokenConfig.sol";
import {ChainTypes} from "../src/ChainTypes.sol";

using TokenConfig for FortisNetToken;

contract FortisNetTokenTest is Test {
    FortisNetToken internal token;
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal treasury = makeAddr("treasury");
    address internal bridgeMinter;

    // Resolved once so assertion sites make no external call: a call placed between `vm.prank` or
    // `vm.expectRevert` and the call under test silently consumes the cheatcode.
    bytes32 internal adminRole;
    bytes32 internal minterRole;
    bytes32 internal pauseRole;

    uint128 internal constant UNIT = 10 ** 6;
    uint64 internal constant SOURCE_CHAIN_ID = 1;
    uint256 internal constant PERMIT_PRIVATE_KEY = 0xA11CE;
    bytes32 internal constant BRIDGE_TRANSFER_ID = keccak256("bridge-transfer");
    bytes32 internal constant SECOND_BRIDGE_TRANSFER_ID = keccak256("second-bridge-transfer");
    bytes32 internal constant SOURCE_BURN_TRANSACTION_HASH = keccak256("source-burn-transaction");

    function setUp() public {
        token = new FortisNetToken(address(this), 1_000 * UNIT);
        token.transfer(alice, 1_000 * UNIT);
        bridgeMinter = address(new BridgeMinterMock());
        token.appointBridgeMinter(bridgeMinter);
        // One registered counterpart serves as both the source of inbound mints and the destination
        // of outbound burns: a route is bidirectional.
        token.registerChainAfterDelay(SOURCE_CHAIN_ID, ChainTypes.EVM);
        adminRole = token.DEFAULT_ADMIN_ROLE();
        minterRole = token.BRIDGE_MINTER_ROLE();
        pauseRole = token.BRIDGE_MINTER_PAUSE_ROLE();
    }

    /// @dev Assert the next call reverts because `account` lacks `role`, not for some other reason.
    function _expectMissingRole(address account, bytes32 role) internal {
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, account, role));
    }

    /// @dev Test-only supply for a scenario. The token has no mint after genesis, so this writes the
    ///      balance and total supply directly, exactly as a mint would account for them.
    function _fund(address account, uint256 amount) internal {
        deal(address(token), account, token.balanceOf(account) + amount, true);
    }

    function testMetadataAndCap() public view {
        assertEq(token.name(), "FortisNet Token");
        assertEq(token.symbol(), "XFN");
        assertEq(token.decimals(), 6);
        assertEq(token.totalSupply(), 1_000 * UNIT);
        assertEq(token.getTransferFee(), 0);
        assertEq(token.getBridgeFee(), 0);
        assertEq(token.getTreasury(), address(0));
        assertEq(token.getMaxBridgeMintAmount(), 1_000_000 * UNIT);
    }

    function testLocalCapIsEnforcedForGenesisAndBridgeMinting() public {
        // Resolve everything that needs a call BEFORE arming a cheatcode: an external call placed
        // between `vm.prank`/`vm.expectRevert` and the call under test consumes the cheatcode.
        uint256 cap = token.MAX_SUPPLY();
        bytes memory capExceeded = abi.encodeWithSelector(FortisNetToken.CapExceeded.selector, cap + 1, cap);

        _fund(address(this), cap - token.totalSupply());
        assertEq(token.totalSupply(), cap);

        vm.expectRevert(capExceeded);
        new FortisNetToken(address(this), cap + 1);

        vm.prank(bridgeMinter);
        vm.expectRevert(capExceeded);
        token.mintForBridge(BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 7, bob, 1, 0);
        assertEq(token.totalSupply(), cap);
    }

    function testPermitSetsAllowanceAndConsumesNonce() public {
        address permitOwner = vm.addr(PERMIT_PRIVATE_KEY);
        uint256 value = 123 * UNIT;
        uint256 deadline = block.timestamp + 1 days;
        (uint8 v, bytes32 r, bytes32 s) = _signPermit(PERMIT_PRIVATE_KEY, permitOwner, bob, value, deadline);

        assertEq(token.nonces(permitOwner), 0);
        token.permit(permitOwner, bob, value, deadline, v, r, s);

        assertEq(token.allowance(permitOwner, bob), value);
        assertEq(token.nonces(permitOwner), 1);

        // Replaying the same signature now recovers a different signer because the nonce moved on.
        vm.expectPartialRevert(ERC20Permit.ERC2612InvalidSigner.selector);
        token.permit(permitOwner, bob, value, deadline, v, r, s);
    }

    function testPermitRejectsExpiredSignature() public {
        address permitOwner = vm.addr(PERMIT_PRIVATE_KEY);
        vm.warp(2 days);
        uint256 deadline = 1 days;
        (uint8 v, bytes32 r, bytes32 s) = _signPermit(PERMIT_PRIVATE_KEY, permitOwner, bob, UNIT, deadline);

        vm.expectRevert(abi.encodeWithSelector(ERC20Permit.ERC2612ExpiredSignature.selector, deadline));
        token.permit(permitOwner, bob, UNIT, deadline, v, r, s);
    }

    function testTransferFeeRoutesToTreasury() public {
        token.setTreasury(treasury);
        token.setTransferFee(token.MAX_FEE_BPS());

        vm.roll(200);
        vm.expectEmit(true, true, true, true, address(token));
        emit FortisNetToken.TransferFeeCollected(alice, bob, treasury, 100 * UNIT, 2 * UNIT);
        vm.prank(alice);
        token.transfer(bob, 100 * UNIT);

        assertEq(token.balanceOf(alice), 900 * UNIT);
        assertEq(token.balanceOf(bob), 98 * UNIT);
        assertEq(token.balanceOf(treasury), 2 * UNIT);
        assertEq(token.totalSupply(), 1_000 * UNIT);
    }

    function testFeeConfigurationIsBoundedAndRequiresTreasury() public {
        uint256 maxFeeBps = token.MAX_FEE_BPS();

        vm.expectPartialRevert(FortisNetToken.TreasuryRequiredForNonZeroFees.selector);
        token.setTransferFee(1);

        vm.expectPartialRevert(FortisNetToken.TreasuryRequiredForNonZeroFees.selector);
        token.setBridgeFee(1);

        token.setTreasury(treasury);
        vm.expectEmit(true, true, false, true, address(token));
        emit FortisNetToken.TransferFeeUpdated(0, 200);
        token.setTransferFee(maxFeeBps);
        vm.expectEmit(true, true, false, true, address(token));
        emit FortisNetToken.BridgeFeeUpdated(0, 200);
        token.setBridgeFee(maxFeeBps);

        vm.expectPartialRevert(FortisNetToken.FeeTooHigh.selector);
        token.setTransferFee(maxFeeBps + 1);

        vm.expectPartialRevert(FortisNetToken.FeeTooHigh.selector);
        token.setBridgeFee(maxFeeBps + 1);

        vm.expectPartialRevert(FortisNetToken.TreasuryRequiredForNonZeroFees.selector);
        token.setTreasury(address(0));

        vm.expectPartialRevert(FortisNetToken.InvalidAddress.selector);
        token.setTreasury(address(token));

        vm.expectEmit(true, true, false, true, address(token));
        emit FortisNetToken.TransferFeeUpdated(200, 0);
        token.setTransferFee(0);
        vm.expectEmit(true, true, false, true, address(token));
        emit FortisNetToken.BridgeFeeUpdated(200, 0);
        token.setBridgeFee(0);
        token.setTreasury(address(0));
        assertEq(token.getTransferFee(), 0);
        assertEq(token.getBridgeFee(), 0);
        assertEq(token.getTreasury(), address(0));
    }

    function testFeeConfigurationIsAdminOnly() public {
        vm.prank(alice);
        _expectMissingRole(alice, adminRole);
        token.setTreasury(treasury);

        vm.prank(alice);
        _expectMissingRole(alice, adminRole);
        token.setTransferFee(0);

        vm.prank(alice);
        _expectMissingRole(alice, adminRole);
        token.setBridgeFee(0);
    }

    function testAdminAndBridgeMinterRolesAreSeparated() public {
        assertFalse(token.hasRole(token.BRIDGE_MINTER_ROLE(), address(this)));
        assertTrue(token.hasRole(token.BRIDGE_MINTER_ROLE(), bridgeMinter));

        _expectMissingRole(address(this), minterRole);
        token.mintForBridge(BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 7, bob, 1, 0);

        vm.prank(alice);
        _expectMissingRole(alice, minterRole);
        token.mintForBridge(BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 7, bob, 1, 0);
    }

    function testMaxBridgeMintAmountIsAdminControlled() public {
        uint128 newLimit = 100 * UNIT;

        vm.prank(alice);
        _expectMissingRole(alice, adminRole);
        token.setMaxBridgeMintAmount(newLimit);

        token.setMaxBridgeMintAmount(newLimit);
        assertEq(token.getMaxBridgeMintAmount(), newLimit);

        vm.startPrank(bridgeMinter);
        vm.expectPartialRevert(FortisNetToken.BridgeMintAmountTooHigh.selector);
        token.mintForBridge(BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 7, bob, newLimit + 1, 0);
        vm.stopPrank();

        vm.expectPartialRevert(FortisNetToken.InvalidBridgeMintLimit.selector);
        token.setMaxBridgeMintAmount(0);

        // Raising is never instant: the setter refuses it and points at the proposal path.
        vm.expectRevert(
            abi.encodeWithSelector(
                FortisNetToken.BridgeMintLimitIncreaseRequiresProposal.selector, newLimit + 1, newLimit
            )
        );
        token.setMaxBridgeMintAmount(newLimit + 1);

        uint256 maxSupply = token.MAX_SUPPLY();
        vm.expectPartialRevert(FortisNetToken.InvalidBridgeMintLimit.selector);
        token.proposeMaxBridgeMintAmount(maxSupply + 1);
        vm.expectPartialRevert(FortisNetToken.InvalidBridgeMintLimit.selector);
        token.proposeMaxBridgeMintAmount(newLimit);
    }

    function testRaisingTheBridgeLimitWaitsTheDelayAndCanBeCancelledByThePauser() public {
        uint256 current = token.getMaxBridgeMintAmount();
        uint256 raised = current * 2;
        uint48 readyAt = uint48(block.timestamp) + token.CONFIG_DELAY();

        vm.expectEmit(false, false, false, true, address(token));
        emit FortisNetToken.MaxBridgeMintAmountProposed(raised, readyAt);
        token.proposeMaxBridgeMintAmount(raised);
        (uint256 pending, uint48 pendingReadyAt,) = token.getPendingMaxBridgeMintAmount();
        assertEq(pending, raised);
        assertEq(pendingReadyAt, readyAt);

        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.ProposalNotReady.selector, readyAt));
        token.activateMaxBridgeMintAmount();
        vm.warp(readyAt);
        vm.prank(alice);
        token.activateMaxBridgeMintAmount();
        assertEq(token.getMaxBridgeMintAmount(), raised);

        // The emergency pauser can stop an increase; it cannot propose one.
        address pauser = makeAddr("pauser");
        token.grantRole(token.BRIDGE_MINTER_PAUSE_ROLE(), pauser);
        token.proposeMaxBridgeMintAmount(raised * 2);
        vm.prank(pauser);
        token.cancelMaxBridgeMintAmountProposal();
        vm.prank(pauser);
        _expectMissingRole(pauser, adminRole);
        token.proposeMaxBridgeMintAmount(raised * 2);
        vm.warp(block.timestamp + token.CONFIG_DELAY());
        vm.expectRevert(FortisNetToken.NoPendingMaxBridgeMintAmount.selector);
        token.activateMaxBridgeMintAmount();
    }

    /// @dev An emergency lowering must not be quietly undone two days later by an increase that was
    ///      proposed before it.
    function testLoweringTheLimitCancelsAPendingRaise() public {
        uint256 current = token.getMaxBridgeMintAmount();
        token.proposeMaxBridgeMintAmount(current * 2);

        vm.expectEmit(false, false, false, true, address(token));
        emit FortisNetToken.MaxBridgeMintAmountProposalCancelled(current * 2);
        token.setMaxBridgeMintAmount(current / 2);

        (uint256 pending,,) = token.getPendingMaxBridgeMintAmount();
        assertEq(pending, 0);
        vm.warp(block.timestamp + token.CONFIG_DELAY());
        vm.expectRevert(FortisNetToken.NoPendingMaxBridgeMintAmount.selector);
        token.activateMaxBridgeMintAmount();
        assertEq(token.getMaxBridgeMintAmount(), current / 2);
    }

    /// @dev The per-transaction limit is a blast-radius limiter, not a supply control. Pinning that
    ///      here so nobody later reads it as a cap on what a compromised bridge can issue.
    function testPerTransactionLimitDoesNotBoundTotalBridgeMinting() public {
        token.setMaxBridgeMintAmount(100 * UNIT);

        for (uint256 i; i < 25; ++i) {
            vm.prank(bridgeMinter);
            token.mintForBridge(
                keccak256(abi.encode("split", i)),
                SOURCE_CHAIN_ID,
                keccak256(abi.encode("burn", i)),
                uint32(i),
                bob,
                100 * UNIT,
                0
            );
        }

        // Twenty-five times the "limit", in one block, entirely within the rules. `pauseBridge` is
        // the control for a compromised minter; this limit is not.
        assertEq(token.balanceOf(bob), 2_500 * UNIT);
        assertEq(token.getMaxBridgeMintAmount(), 100 * UNIT);
    }

    /// @dev Lowering the limit strands transfers whose source burn already happened, because a bridge
    ///      mint settles an irreversible burn. Decreases must wait for in-flight burns to settle.
    function testLoweringTheBridgeLimitStrandsAnAlreadyBurnedTransfer() public {
        token.setMaxBridgeMintAmount(1_000 * UNIT);
        // A source chain burns 900 XFN while that limit is in force.

        token.setMaxBridgeMintAmount(100 * UNIT);

        vm.prank(bridgeMinter);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.BridgeMintAmountTooHigh.selector, 900 * UNIT, 100 * UNIT));
        token.mintForBridge(BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 7, bob, 900 * UNIT, 0);
        assertEq(token.balanceOf(bob), 0);

        // Releasing it means raising the limit for everyone, not just for the stuck transfer, and the
        // raise itself waits out `CONFIG_DELAY`.
        token.raiseMaxBridgeMintAmount(900 * UNIT);
        vm.prank(bridgeMinter);
        token.mintForBridge(BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 7, bob, 900 * UNIT, 0);
        assertEq(token.balanceOf(bob), 900 * UNIT);
    }

    function testBridgeMinterRoleCannotBeGrantedToEoa() public {
        address eoa = makeAddr("bridgeMinterEoa");

        (bool success, bytes memory returndata) = address(token).call(
            abi.encodeWithSelector(FortisNetToken.grantRole.selector, token.BRIDGE_MINTER_ROLE(), eoa)
        );

        assertFalse(success);
        assertEq(returndata, abi.encodeWithSelector(FortisNetToken.BridgeMinterRoleManagedBySetter.selector));

        // Code is checked at activation, so a not-yet-deployed bridge can be proposed in advance.
        token.proposeBridgeMinter(eoa);
        vm.warp(block.timestamp + token.CONFIG_DELAY());
        vm.expectPartialRevert(FortisNetToken.BridgeMinterMustBeContract.selector);
        token.activateBridgeMinter();
        token.cancelBridgeMinterProposal();

        (success, returndata) = address(token).call(
            abi.encodeWithSelector(FortisNetToken.revokeRole.selector, token.BRIDGE_MINTER_ROLE(), bridgeMinter)
        );
        assertFalse(success);
        assertEq(returndata, abi.encodeWithSelector(FortisNetToken.BridgeMinterRoleManagedBySetter.selector));

        bytes32 bridgeMinterRole = token.BRIDGE_MINTER_ROLE();
        vm.prank(bridgeMinter);
        (success, returndata) = address(token).call(
            abi.encodeWithSelector(FortisNetToken.renounceRole.selector, bridgeMinterRole, bridgeMinter)
        );
        assertFalse(success);
        assertEq(returndata, abi.encodeWithSelector(FortisNetToken.BridgeMinterRoleManagedBySetter.selector));
    }

    // ------------------------------------------------------------------------
    // DELAYED BRIDGE-MINTER APPOINTMENT
    // ------------------------------------------------------------------------

    function testConfigDelayIsAFixedTwoDays() public view {
        assertEq(token.CONFIG_DELAY(), 2 days);
    }

    function testBridgeMinterAppointmentWaitsTheFullDelayAndAnyoneCanActivate() public {
        address candidate = address(new BridgeMinterMock());
        uint48 readyAt = uint48(block.timestamp) + token.CONFIG_DELAY();

        vm.expectEmit(true, false, false, true, address(token));
        emit FortisNetToken.BridgeMinterProposed(candidate, readyAt);
        token.proposeBridgeMinter(candidate);
        (address pending, uint48 pendingReadyAt,) = token.getPendingBridgeMinter();
        assertEq(pending, candidate);
        assertEq(pendingReadyAt, readyAt);

        // Nothing changes before the delay, not even one second early.
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.ProposalNotReady.selector, readyAt));
        token.activateBridgeMinter();
        vm.warp(readyAt - 1);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.ProposalNotReady.selector, readyAt));
        token.activateBridgeMinter();
        assertEq(token.getBridgeMinter(), bridgeMinter, "the old minter stays in office during the delay");

        // Activation is permissionless: the administrator already fixed the outcome.
        vm.warp(readyAt);
        vm.expectEmit(true, true, false, false, address(token));
        emit FortisNetToken.BridgeMinterUpdated(bridgeMinter, candidate);
        vm.prank(alice);
        token.activateBridgeMinter();

        assertEq(token.getBridgeMinter(), candidate);
        assertTrue(token.hasRole(minterRole, candidate));
        assertFalse(token.hasRole(minterRole, bridgeMinter));
        (pending, pendingReadyAt,) = token.getPendingBridgeMinter();
        assertEq(pending, address(0));
        assertEq(pendingReadyAt, 0);

        // The proposal is consumed.
        vm.expectRevert(FortisNetToken.NoPendingBridgeMinter.selector);
        token.activateBridgeMinter();
    }

    function testClearingTheBridgeMinterAndCancellingAProposalAreInstant() public {
        token.clearBridgeMinter();
        assertEq(token.getBridgeMinter(), address(0));
        assertFalse(token.hasRole(minterRole, bridgeMinter));
        vm.expectRevert(FortisNetToken.BridgeMinterUnchanged.selector);
        token.clearBridgeMinter();

        // With no minter in office, a pending proposal is withdrawn with an instant cancel.
        address candidate = address(new BridgeMinterMock());
        token.proposeBridgeMinter(candidate);
        vm.expectEmit(true, false, false, false, address(token));
        emit FortisNetToken.BridgeMinterProposalCancelled(candidate);
        token.cancelBridgeMinterProposal();

        vm.warp(block.timestamp + token.CONFIG_DELAY());
        vm.expectRevert(FortisNetToken.NoPendingBridgeMinter.selector);
        token.activateBridgeMinter();
        vm.expectRevert(FortisNetToken.NoPendingBridgeMinter.selector);
        token.cancelBridgeMinterProposal();
    }

    function testANewBridgeMinterProposalReplacesTheOldOneAndRestartsTheClock() public {
        address first = address(new BridgeMinterMock());
        address second = address(new BridgeMinterMock());
        token.proposeBridgeMinter(first);
        vm.warp(block.timestamp + 1 days);

        vm.expectEmit(true, false, false, false, address(token));
        emit FortisNetToken.BridgeMinterProposalCancelled(first);
        token.proposeBridgeMinter(second);
        uint48 readyAt = uint48(block.timestamp) + token.CONFIG_DELAY();

        // The first proposal's deadline passes, but only the second is pending, on its own clock.
        vm.warp(block.timestamp + 1 days);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.ProposalNotReady.selector, readyAt));
        token.activateBridgeMinter();
        vm.warp(readyAt);
        token.activateBridgeMinter();
        assertEq(token.getBridgeMinter(), second);
    }

    /// @dev A predicted CREATE2 address can be proposed before the bridge exists, so the minter and
    ///      the counterpart chain can wait out the delay together; the code check runs at activation.
    function testAnUndeployedBridgeCanBeProposedAndActivatesOnceDeployed() public {
        address predicted = makeAddr("predictedBridge");
        token.proposeBridgeMinter(predicted);
        vm.warp(block.timestamp + token.CONFIG_DELAY());
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.BridgeMinterMustBeContract.selector, predicted));
        token.activateBridgeMinter();

        vm.etch(predicted, address(new BridgeMinterMock()).code);
        token.activateBridgeMinter();
        assertEq(token.getBridgeMinter(), predicted);
    }

    function testProposalsExpireAfterTheirWindow() public {
        address candidate = address(new BridgeMinterMock());
        token.proposeBridgeMinter(candidate);
        uint48 expiresAt = uint48(block.timestamp) + token.CONFIG_DELAY() + token.PROPOSAL_WINDOW();

        vm.warp(expiresAt);
        (address pending,, uint48 reportedExpiry) = token.getPendingBridgeMinter();
        assertEq(pending, candidate, "still live on the last second of its window");
        assertEq(reportedExpiry, expiresAt);

        vm.warp(expiresAt + 1);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.ProposalExpired.selector, expiresAt));
        token.activateBridgeMinter();
        (pending,,) = token.getPendingBridgeMinter();
        assertEq(pending, address(0), "an expired proposal is not reported as pending");
        vm.expectRevert(FortisNetToken.NoPendingBridgeMinter.selector);
        token.cancelBridgeMinterProposal();
    }

    /// @dev An outgoing administrator's proposals must not outlive it: not across a handover, and
    ///      not after a renounce, when nobody would be left to cancel them.
    function testPendingProposalsDieWithTheAdministratorThatMadeThem() public {
        address candidate = address(new BridgeMinterMock());
        token.proposeBridgeMinter(candidate);
        token.proposeChain(8453, ChainTypes.EVM);
        token.proposeMaxBridgeMintAmount(token.getMaxBridgeMintAmount() + 1);

        address successor = makeAddr("successor");
        token.beginDefaultAdminTransfer(successor);
        (, uint48 schedule) = token.pendingDefaultAdmin();
        vm.warp(uint256(schedule) + 1);
        vm.expectEmit(false, false, false, true, address(token));
        emit FortisNetToken.ProposalsInvalidated(1);
        vm.prank(successor);
        token.acceptDefaultAdminTransfer();

        vm.expectRevert(FortisNetToken.NoPendingBridgeMinter.selector);
        token.activateBridgeMinter();
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.NoPendingChain.selector, uint64(8453)));
        token.activateChain(8453);
        vm.expectRevert(FortisNetToken.NoPendingMaxBridgeMintAmount.selector);
        token.activateMaxBridgeMintAmount();

        // The successor's own proposals work, and a stranger "renouncing" the admin role it does not
        // hold voids nothing.
        vm.prank(successor);
        token.proposeChain(8453, ChainTypes.EVM);
        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        token.renounceRole(adminRole, stranger);
        vm.warp(block.timestamp + token.CONFIG_DELAY());
        token.activateChain(8453);
        assertEq(token.getChainType(8453), ChainTypes.EVM);

        // A real renounce voids what is pending, leaving nothing anyone could activate later.
        vm.prank(successor);
        token.proposeChain(10, ChainTypes.EVM);
        vm.prank(successor);
        token.beginDefaultAdminTransfer(address(0));
        (, schedule) = token.pendingDefaultAdmin();
        vm.warp(uint256(schedule) + 1);
        vm.prank(successor);
        token.renounceRole(adminRole, successor);
        vm.warp(block.timestamp + token.CONFIG_DELAY());
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.NoPendingChain.selector, uint64(10)));
        token.activateChain(10);
    }

    function testTheEmergencyPauserCanCancelProposalsButNotMakeThem() public {
        address pauser = makeAddr("pauser");
        token.grantRole(token.BRIDGE_MINTER_PAUSE_ROLE(), pauser);
        address candidate = address(new BridgeMinterMock());
        token.proposeBridgeMinter(candidate);
        token.proposeChain(8453, ChainTypes.EVM);

        vm.startPrank(pauser);
        token.cancelBridgeMinterProposal();
        token.cancelChainProposal(8453);
        _expectMissingRole(pauser, adminRole);
        token.proposeBridgeMinter(candidate);
        _expectMissingRole(pauser, adminRole);
        token.clearBridgeMinter();
        vm.stopPrank();

        // Anyone else is refused, naming the role that would have allowed it.
        token.proposeChain(8453, ChainTypes.EVM);
        bytes32 pauseRole_ = token.BRIDGE_MINTER_PAUSE_ROLE();
        vm.prank(alice);
        _expectMissingRole(alice, pauseRole_);
        token.cancelChainProposal(8453);
    }

    function testClearingTheMinterAlsoCancelsAPendingProposal() public {
        address candidate = address(new BridgeMinterMock());
        token.proposeBridgeMinter(candidate);
        vm.expectEmit(true, false, false, false, address(token));
        emit FortisNetToken.BridgeMinterProposalCancelled(candidate);
        token.clearBridgeMinter();

        (address pending,,) = token.getPendingBridgeMinter();
        assertEq(pending, address(0));
        vm.warp(block.timestamp + token.CONFIG_DELAY());
        vm.expectRevert(FortisNetToken.NoPendingBridgeMinter.selector);
        token.activateBridgeMinter();
    }

    /// @dev State can change during the delay; activation re-applies every check.
    function testActivationRechecksTheCandidate() public {
        address candidate = address(new BridgeMinterMock());
        bytes32 recoveryRole = token.RECOVERY_ROLE();

        token.proposeBridgeMinter(candidate);
        token.grantRole(recoveryRole, candidate);
        vm.warp(block.timestamp + token.CONFIG_DELAY());
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.BridgeMinterCannotHoldRecoveryRole.selector, candidate));
        token.activateBridgeMinter();
        token.revokeRole(recoveryRole, candidate);

        token.beginDefaultAdminTransfer(candidate);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.AdminCannotBeBridgeMinter.selector, candidate));
        token.activateBridgeMinter();
        token.cancelDefaultAdminTransfer();

        token.activateBridgeMinter();
        assertEq(token.getBridgeMinter(), candidate);
    }

    function testBridgeMinterSetterRejectsUnchangedAccount() public {
        vm.expectPartialRevert(FortisNetToken.BridgeMinterUnchanged.selector);
        token.proposeBridgeMinter(bridgeMinter);
    }

    function testRenounceRoleChecksBridgeConfirmationAndSupportsOtherRoles() public {
        bytes32 bridgeMinterRole = token.BRIDGE_MINTER_ROLE();
        vm.prank(alice);
        // alice is not `bridgeMinter`, so the confirmation check fires before the setter guard.
        vm.expectRevert(IAccessControl.AccessControlBadConfirmation.selector);
        token.renounceRole(bridgeMinterRole, bridgeMinter);

        bytes32 feeExemptRole = token.FEE_EXEMPT_ROLE();
        token.grantRole(feeExemptRole, bob);
        vm.prank(bob);
        token.renounceRole(feeExemptRole, bob);
        assertFalse(token.hasRole(feeExemptRole, bob));
    }

    function testConstructorRejectsZeroAdmin() public {
        // The base contract rejects this before the token constructor body runs, so the token's own
        // `InvalidAddress` check is unreachable defence in depth. Assert the error that really fires,
        // rather than a bare `expectRevert` that would pass on either.
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControlDefaultAdminRules.AccessControlInvalidDefaultAdmin.selector, address(0)
            )
        );
        new FortisNetToken(address(0), 0);
    }

    /// @dev The genesis supply lands on the administrator, which in production is a Timelock, so
    ///      distributing it is itself a delayed governance operation.
    function testGenesisSupplyHeldByATimelockIsDistributedThroughItsDelay() public {
        uint256 minDelay = token.ADMIN_DELAY();
        address[] memory proposers = new address[](1);
        proposers[0] = address(this);
        address[] memory executors = new address[](1);
        executors[0] = address(this);
        TimelockController timelock = new TimelockController(minDelay, proposers, executors, address(0));
        FortisNetToken timelockedToken = new FortisNetToken(address(timelock), 10 * UNIT);
        assertEq(timelockedToken.balanceOf(address(timelock)), 10 * UNIT);

        bytes memory transferCall = abi.encodeCall(IERC20.transfer, (bob, UNIT));
        bytes32 salt = keccak256("timelocked-distribution");
        timelock.schedule(address(timelockedToken), 0, transferCall, bytes32(0), salt, minDelay);
        bytes32 operationId = timelock.hashOperation(address(timelockedToken), 0, transferCall, bytes32(0), salt);
        bytes32 readyMask = bytes32(1 << uint8(TimelockController.OperationState.Ready));

        vm.expectRevert(
            abi.encodeWithSignature("TimelockUnexpectedOperationState(bytes32,bytes32)", operationId, readyMask)
        );
        timelock.execute(address(timelockedToken), 0, transferCall, bytes32(0), salt);

        vm.warp(block.timestamp + minDelay);
        timelock.execute(address(timelockedToken), 0, transferCall, bytes32(0), salt);

        assertEq(timelockedToken.balanceOf(bob), UNIT);
        assertEq(timelockedToken.balanceOf(address(timelock)), 9 * UNIT);
        assertEq(timelockedToken.totalSupply(), 10 * UNIT, "distribution moves supply, it never creates it");
        assertEq(timelockedToken.defaultAdmin(), address(timelock));
    }

    function testBridgeMinterRoleCanBeDelegatedAndRevoked() public {
        address secondBridgeMinter = address(new BridgeMinterMock());
        token.appointBridgeMinter(secondBridgeMinter);
        assertEq(token.getBridgeMinter(), secondBridgeMinter);
        assertFalse(token.hasRole(token.BRIDGE_MINTER_ROLE(), bridgeMinter));
        assertTrue(token.hasRole(token.BRIDGE_MINTER_ROLE(), secondBridgeMinter));

        vm.prank(secondBridgeMinter);
        token.mintForBridge(SECOND_BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 8, bob, UNIT, 0);
        assertEq(token.balanceOf(bob), UNIT);

        token.clearBridgeMinter();
        assertEq(token.getBridgeMinter(), address(0));
        assertFalse(token.hasRole(token.BRIDGE_MINTER_ROLE(), secondBridgeMinter));

        vm.prank(secondBridgeMinter);
        _expectMissingRole(secondBridgeMinter, minterRole);
        token.mintForBridge(
            keccak256("revoked-bridge-transfer"), SOURCE_CHAIN_ID, keccak256("second-burn"), 1, bob, UNIT, 0
        );
    }

    function testBurnIsNotCharged() public {
        token.setTreasury(treasury);
        token.setTransferFee(token.MAX_FEE_BPS());

        _fund(bob, 100 * UNIT);
        assertEq(token.balanceOf(bob), 100 * UNIT);
        assertEq(token.balanceOf(treasury), 0);

        vm.prank(bob);
        token.burn(40 * UNIT);
        assertEq(token.balanceOf(treasury), 0);
        assertEq(token.totalSupply(), 1_060 * UNIT);
    }

    function testBridgePauseOnlyBlocksBridgeMinting() public {
        token.pauseBridge();
        assertTrue(token.isBridgePaused());

        vm.prank(bridgeMinter);
        vm.expectPartialRevert(FortisNetToken.BridgeMintingPaused.selector);
        token.mintForBridge(BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 7, bob, 100 * UNIT, 0);

        _fund(bob, 100 * UNIT);
        vm.prank(alice);
        token.transfer(bob, 1);

        token.unpauseBridge();
        assertFalse(token.isBridgePaused());
        _mintForBridge(bob, 100 * UNIT);
        assertEq(token.balanceOf(bob), 200 * UNIT + 1);
    }

    function testBridgePauseIsRoleControlled() public {
        vm.prank(alice);
        _expectMissingRole(alice, pauseRole);
        token.pauseBridge();

        token.pauseBridge();
        // Unpausing is deliberately gated on the administrator, not on the emergency pauser.
        vm.prank(alice);
        _expectMissingRole(alice, adminRole);
        token.unpauseBridge();
    }

    function testBridgePauseRoleCanBeDelegatedAndRevoked() public {
        address bridgePauseOperator = makeAddr("bridgePauseOperator");
        token.grantRole(token.BRIDGE_MINTER_PAUSE_ROLE(), bridgePauseOperator);

        vm.prank(bridgePauseOperator);
        token.pauseBridge();
        assertTrue(token.isBridgePaused());

        // `unpauseBridge` is gated on DEFAULT_ADMIN_ROLE, so asserting against it would prove
        // nothing about this revocation. `pauseBridge` is the function this role actually gates.
        token.revokeRole(token.BRIDGE_MINTER_PAUSE_ROLE(), bridgePauseOperator);
        token.unpauseBridge();
        assertFalse(token.isBridgePaused());

        vm.prank(bridgePauseOperator);
        _expectMissingRole(bridgePauseOperator, pauseRole);
        token.pauseBridge();
        assertFalse(token.isBridgePaused());
    }

    function testBridgeMintSplitsConfiguredFee() public {
        token.setTreasury(treasury);
        token.setBridgeFee(token.MAX_FEE_BPS());

        // The fee event precedes `BridgeMint`, mirroring how `TransferFeeCollected` follows the
        // `Transfer` pair it describes on the ordinary path.
        vm.expectEmit(true, true, true, true, address(token));
        emit FortisNetToken.BridgeFeeCollected(BRIDGE_TRANSFER_ID, bob, treasury, 100 * UNIT, 2 * UNIT);
        vm.expectEmit(true, true, true, true, address(token));
        emit FortisNetToken.BridgeMint(
            BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 7, bob, 100 * UNIT, 98 * UNIT
        );
        (uint256 recipientAmount, uint256 feeAmount) = _mintForBridge(bob, 100 * UNIT);

        assertEq(recipientAmount, 98 * UNIT);
        assertEq(feeAmount, 2 * UNIT);
        assertEq(token.balanceOf(bob), 98 * UNIT);
        assertEq(token.balanceOf(treasury), 2 * UNIT);
        assertEq(token.totalSupply(), 1_100 * UNIT);

        FortisNetToken.BridgeMintRecord memory record = token.getBridgeMintRecords(BRIDGE_TRANSFER_ID);
        assertEq(record.sourceChainId, SOURCE_CHAIN_ID);
        assertEq(record.sourceBurnReference, SOURCE_BURN_TRANSACTION_HASH);
        assertEq(record.sourceBurnIndex, 7);
        assertEq(record.grossAmount, 100 * UNIT);
        assertEq(record.grossAmount - record.recipientAmount, feeAmount);
        assertEq(record.recipient, bob);
        assertEq(record.recipientAmount, 98 * UNIT);

        vm.expectPartialRevert(FortisNetToken.BridgeTransferAlreadyMinted.selector);
        vm.prank(bridgeMinter);
        token.mintForBridge(BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 7, bob, 100 * UNIT, 0);
    }

    function testBridgeMintEmitsCompleteEventData() public {
        vm.expectEmit(true, true, true, true, address(token));
        emit FortisNetToken.BridgeMint(
            BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 7, bob, 100 * UNIT, 100 * UNIT
        );

        _mintForBridge(bob, 100 * UNIT);
    }

    function testBridgeMintRejectsDuplicateSourceBurnEvidence() public {
        _mintForBridge(bob, 100 * UNIT);

        bytes32 sourceBurnId = token.computeSourceBurnId(SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 7);
        assertEq(token.bridgeMintTransferIdsBySourceBurn(sourceBurnId), BRIDGE_TRANSFER_ID);

        vm.prank(bridgeMinter);
        vm.expectPartialRevert(FortisNetToken.SourceBurnAlreadyMinted.selector);
        token.mintForBridge(
            SECOND_BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 7, bob, 100 * UNIT, 0
        );
    }

    function testBridgeMintAllowsDifferentSourceLogIndexes() public {
        _mintForBridge(bob, UNIT);

        vm.prank(bridgeMinter);
        token.mintForBridge(SECOND_BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 8, bob, UNIT, 0);

        bytes32 firstSourceBurnId = token.computeSourceBurnId(SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 7);
        bytes32 secondSourceBurnId = token.computeSourceBurnId(SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 8);
        assertEq(token.bridgeMintTransferIdsBySourceBurn(firstSourceBurnId), BRIDGE_TRANSFER_ID);
        assertEq(token.bridgeMintTransferIdsBySourceBurn(secondSourceBurnId), SECOND_BRIDGE_TRANSFER_ID);
    }

    function testBridgeMintRejectsInvalidEvidenceAndMinimumAmount() public {
        vm.startPrank(bridgeMinter);

        vm.expectPartialRevert(FortisNetToken.InvalidBridgeMintEvidence.selector);
        token.mintForBridge(bytes32(0), SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 7, bob, UNIT, 0);

        // Chain zero can never be registered.
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.ChainNotRegistered.selector, uint64(0)));
        token.mintForBridge(BRIDGE_TRANSFER_ID, 0, SOURCE_BURN_TRANSACTION_HASH, 7, bob, UNIT, 0);

        vm.expectPartialRevert(FortisNetToken.InvalidBridgeMintEvidence.selector);
        token.mintForBridge(BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, bytes32(0), 7, bob, UNIT, 0);

        vm.expectPartialRevert(FortisNetToken.MinimumRecipientAmountNotMet.selector);
        token.mintForBridge(BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 7, bob, UNIT, UNIT + 1);

        vm.stopPrank();
        assertEq(token.totalSupply(), 1_000 * UNIT);
        assertEq(
            token.bridgeMintTransferIdsBySourceBurn(
                token.computeSourceBurnId(SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 7)
            ),
            bytes32(0)
        );
    }

    function testBridgeMintRejectsZeroRecipientAndAmount() public {
        vm.startPrank(bridgeMinter);

        vm.expectPartialRevert(FortisNetToken.InvalidAddress.selector);
        token.mintForBridge(BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 7, address(0), UNIT, 0);

        vm.expectPartialRevert(FortisNetToken.InvalidAmount.selector);
        token.mintForBridge(BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 7, bob, 0, 0);

        vm.stopPrank();
    }

    function testBridgeMintToTreasuryDoesNotChargeBridgeFee() public {
        token.setTreasury(treasury);
        token.setBridgeFee(100);

        bytes32 transferId = keccak256("treasury-bridge-transfer");
        vm.prank(bridgeMinter);
        (uint256 recipientAmount, uint256 feeAmount) = token.mintForBridge(
            transferId, SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 9, treasury, 100 * UNIT, 100 * UNIT
        );

        assertEq(recipientAmount, 100 * UNIT);
        assertEq(feeAmount, 0);
        assertEq(token.balanceOf(treasury), 100 * UNIT);
    }

    function testBridgeMintHonoursTheRecipientFeeExemption() public {
        token.setTreasury(treasury);
        token.setBridgeFee(token.MAX_FEE_BPS());
        token.grantRole(token.FEE_EXEMPT_ROLE(), bob);

        // A fee-exempt recipient receives the full gross amount, exactly as for ordinary transfers.
        (uint256 recipientAmount, uint256 feeAmount) = _mintForBridge(bob, 100 * UNIT);
        assertEq(recipientAmount, 100 * UNIT);
        assertEq(feeAmount, 0);
        assertEq(token.balanceOf(bob), 100 * UNIT);
        assertEq(token.balanceOf(treasury), 0);

        // A recipient without the exemption still pays it.
        address charlie = makeAddr("charlie");
        vm.prank(bridgeMinter);
        (recipientAmount, feeAmount) = token.mintForBridge(
            SECOND_BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 8, charlie, 100 * UNIT, 0
        );
        assertEq(recipientAmount, 98 * UNIT);
        assertEq(feeAmount, 2 * UNIT);
        assertEq(token.balanceOf(treasury), 2 * UNIT);
    }

    /// @dev The undercount this guards against: the treasury leg of a bridge mint is itself a mint,
    ///      so it never produces `TransferFeeCollected`. An indexer summing only that event reports
    ///      zero bridge revenue. `BridgeFeeCollected` is the event that carries it.
    function testBridgeMintFeeIsReportedByBridgeFeeCollectedNotTransferFeeCollected() public {
        token.setTreasury(treasury);
        token.setBridgeFee(token.MAX_FEE_BPS());

        vm.recordLogs();
        _mintForBridge(bob, 100 * UNIT);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        uint256 bridgeFeeEvents;
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(
                logs[i].topics[0] != FortisNetToken.TransferFeeCollected.selector,
                "bridge fee reported as a transfer fee"
            );
            if (logs[i].topics[0] != FortisNetToken.BridgeFeeCollected.selector) continue;
            ++bridgeFeeEvents;
            assertEq(logs[i].topics[1], BRIDGE_TRANSFER_ID);
            assertEq(address(uint160(uint256(logs[i].topics[2]))), bob);
            assertEq(address(uint160(uint256(logs[i].topics[3]))), treasury);
            (uint128 grossAmount, uint128 feeAmount) = abi.decode(logs[i].data, (uint128, uint128));
            assertEq(grossAmount, 100 * UNIT);
            assertEq(feeAmount, 2 * UNIT);
        }
        assertEq(bridgeFeeEvents, 1, "expected exactly one BridgeFeeCollected");
    }

    function testBridgeFeeCollectedIsOnlyEmittedWhenAFeeIsActuallyTaken() public {
        token.setTreasury(treasury);
        token.setBridgeFee(token.MAX_FEE_BPS());
        token.grantRole(token.FEE_EXEMPT_ROLE(), bob);
        address charlie = makeAddr("charlie");

        vm.recordLogs();
        // Exempt recipient: no fee is split off.
        _mintForBridge(bob, 100 * UNIT);
        // One unit at 2% rounds the fee down to zero.
        vm.prank(bridgeMinter);
        token.mintForBridge(SECOND_BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 8, charlie, 1, 0);
        // Fee disabled.
        token.setBridgeFee(0);
        vm.prank(bridgeMinter);
        token.mintForBridge(
            keccak256("third-bridge-transfer"), SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 9, charlie, 100 * UNIT, 0
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();

        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != FortisNetToken.BridgeFeeCollected.selector, "fee event without a fee");
        }
        assertEq(token.balanceOf(treasury), 0);
    }

    function testBurnForBridgeEmitsProvenanceAndIsFeeFree() public {
        token.setTreasury(treasury);
        token.setTransferFee(token.MAX_FEE_BPS());
        _fund(bridgeMinter, 100 * UNIT);
        uint256 supplyBefore = token.totalSupply();

        vm.expectEmit(true, true, true, true, address(token));
        emit IERC20.Transfer(bridgeMinter, address(0), 40 * UNIT);
        vm.expectEmit(true, true, true, true, address(token));
        emit FortisNetToken.BridgeBurn(BRIDGE_TRANSFER_ID, bridgeMinter, SOURCE_CHAIN_ID, 40 * UNIT);
        vm.prank(bridgeMinter);
        token.burnForBridge(BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, 40 * UNIT);

        assertEq(token.balanceOf(bridgeMinter), 60 * UNIT);
        assertEq(token.balanceOf(treasury), 0, "a bridge burn must not be charged the transfer fee");
        assertEq(token.totalSupply(), supplyBefore - 40 * UNIT);

        // The token does not deduplicate transfer IDs on this path; that is the bridge's job and a
        // repeat here is something reconciliation flags rather than something the token prevents.
        vm.prank(bridgeMinter);
        token.burnForBridge(BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, 10 * UNIT);
        assertEq(token.balanceOf(bridgeMinter), 50 * UNIT);
    }

    function testBurnForBridgeIsRestrictedToTheBridgeMinter() public {
        vm.prank(alice);
        _expectMissingRole(alice, minterRole);
        token.burnForBridge(BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, UNIT);
        // Only the provenance is gated; alice can still burn her own tokens the ordinary way.
        vm.prank(alice);
        token.burn(UNIT);
        assertEq(token.balanceOf(alice), 999 * UNIT);

        // Rotating the minter moves burn authority with it, and clearing it removes it entirely.
        address secondBridgeMinter = address(new BridgeMinterMock());
        token.appointBridgeMinter(secondBridgeMinter);
        vm.prank(bridgeMinter);
        _expectMissingRole(bridgeMinter, minterRole);
        token.burnForBridge(BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, UNIT);

        token.clearBridgeMinter();
        vm.prank(secondBridgeMinter);
        _expectMissingRole(secondBridgeMinter, minterRole);
        token.burnForBridge(BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, UNIT);
    }

    function testBurnForBridgeRejectsEmptyTransferIdZeroAmountAndOverdraft() public {
        _fund(bridgeMinter, 10 * UNIT);
        vm.startPrank(bridgeMinter);

        vm.expectRevert(FortisNetToken.InvalidBridgeBurnEvidence.selector);
        token.burnForBridge(bytes32(0), SOURCE_CHAIN_ID, UNIT);

        vm.expectRevert(FortisNetToken.InvalidAmount.selector);
        token.burnForBridge(BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, 0);

        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, bridgeMinter, 10 * UNIT, 11 * UNIT)
        );
        token.burnForBridge(BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, 11 * UNIT);

        vm.stopPrank();
        assertEq(token.balanceOf(bridgeMinter), 10 * UNIT);
        assertEq(token.totalSupply(), 1_010 * UNIT);
    }

    /// @dev `pauseBridge` halts issuance. A burn cannot inflate anything, and the bridge could destroy
    ///      its own escrow through `burn` regardless, so `burnForBridge` is deliberately not gated on it.
    function testBurnForBridgeIgnoresTheBridgePause() public {
        _fund(bridgeMinter, 10 * UNIT);

        token.pauseBridge();
        vm.prank(bridgeMinter);
        token.burnForBridge(BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, UNIT);
        assertEq(token.balanceOf(bridgeMinter), 9 * UNIT);
        token.unpauseBridge();
    }

    function testTransferAndBridgeFeesAreIndependent() public {
        token.setTreasury(treasury);
        token.setTransferFee(100);
        token.setBridgeFee(200);

        vm.prank(alice);
        token.transfer(bob, 100 * UNIT);
        (uint256 recipientAmount, uint256 feeAmount) = _mintForBridge(bob, 100 * UNIT);

        assertEq(token.balanceOf(bob), 99 * UNIT + 98 * UNIT);
        assertEq(token.balanceOf(treasury), 1 * UNIT + 2 * UNIT);
        assertEq(recipientAmount, 98 * UNIT);
        assertEq(feeAmount, 2 * UNIT);
    }

    function testFeesRoundDownToTheSmallestTokenUnit() public {
        token.setTreasury(treasury);
        token.setTransferFee(100);

        vm.prank(alice);
        token.transfer(bob, 1);
        assertEq(token.balanceOf(bob), 1);
        assertEq(token.balanceOf(treasury), 0);

        vm.prank(alice);
        token.transfer(bob, 101);
        assertEq(token.balanceOf(bob), 101);
        assertEq(token.balanceOf(treasury), 1);

        token.setBridgeFee(100);
        vm.prank(bridgeMinter);
        (uint256 recipientAmount, uint256 feeAmount) =
            token.mintForBridge(BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 7, bob, 101, 100);
        assertEq(recipientAmount, 100);
        assertEq(feeAmount, 1);
    }

    function testFeeExemptAccountTransfersExactly() public {
        token.setTreasury(treasury);
        token.setTransferFee(token.MAX_FEE_BPS());
        token.grantRole(token.FEE_EXEMPT_ROLE(), alice);

        vm.prank(alice);
        token.transfer(bob, 100 * UNIT);

        assertEq(token.balanceOf(bob), 100 * UNIT);
        assertEq(token.balanceOf(treasury), 0);
    }

    function testFntRecoveryIsFeeFreeWhileOrdinaryTransfersAreCharged() public {
        token.setTreasury(treasury);
        token.setTransferFee(token.MAX_FEE_BPS());
        token.grantRole(token.RECOVERY_ROLE(), bob);

        vm.prank(alice);
        token.transfer(bob, 100 * UNIT);
        assertEq(token.balanceOf(bob), 98 * UNIT);
        assertEq(token.balanceOf(treasury), 2 * UNIT);

        token.grantRole(token.FEE_EXEMPT_ROLE(), bob);
        vm.prank(alice);
        token.transfer(bob, 100 * UNIT);
        assertEq(token.balanceOf(bob), 198 * UNIT);
        assertEq(token.balanceOf(treasury), 2 * UNIT);

        _fund(address(token), 10 * UNIT);
        token.recoverERC20(IERC20(address(token)), alice, 10 * UNIT);
        assertEq(token.balanceOf(alice), 810 * UNIT);
        assertEq(token.balanceOf(treasury), 2 * UNIT);
    }

    function testRecoveryValidatesAddressesAndAmount() public {
        vm.expectPartialRevert(FortisNetToken.InvalidAddress.selector);
        token.recoverERC20(IERC20(address(0)), alice, UNIT);

        vm.expectPartialRevert(FortisNetToken.InvalidAddress.selector);
        token.recoverERC20(IERC20(address(token)), address(0), UNIT);

        vm.expectPartialRevert(FortisNetToken.InvalidAmount.selector);
        token.recoverERC20(IERC20(address(token)), alice, 0);
    }

    function testRecoveryHandlesExternalERC20() public {
        RecoverableERC20Mock externalToken = new RecoverableERC20Mock();
        externalToken.mint(address(token), UNIT);
        token.recoverERC20(IERC20(address(externalToken)), bob, UNIT);
        assertEq(externalToken.balanceOf(bob), UNIT);
        assertEq(externalToken.balanceOf(address(token)), 0);
    }

    function testRecoverERC20RequiresBothRecoveryAndFeeExemptRoles() public {
        address recoveryOperator = makeAddr("recoveryOperator");
        token.setTreasury(treasury);
        token.setTransferFee(token.MAX_FEE_BPS());
        _fund(address(token), 10 * UNIT);

        bytes32 recoveryRole = token.RECOVERY_ROLE();
        bytes32 feeExemptRole = token.FEE_EXEMPT_ROLE();

        vm.prank(recoveryOperator);
        _expectMissingRole(recoveryOperator, recoveryRole);
        token.recoverERC20(IERC20(address(token)), alice, 10 * UNIT);

        token.grantRole(recoveryRole, recoveryOperator);
        vm.prank(recoveryOperator);
        _expectMissingRole(recoveryOperator, feeExemptRole);
        token.recoverERC20(IERC20(address(token)), alice, 10 * UNIT);
        assertEq(token.balanceOf(address(token)), 10 * UNIT);

        token.grantRole(token.FEE_EXEMPT_ROLE(), recoveryOperator);
        vm.prank(recoveryOperator);
        token.recoverERC20(IERC20(address(token)), alice, 10 * UNIT);
        assertEq(token.balanceOf(alice), 1_010 * UNIT);
        assertEq(token.balanceOf(treasury), 0);

        // The documented dual-role policy also exempts this operator's ordinary transfers.
        vm.prank(alice);
        token.transfer(recoveryOperator, 100 * UNIT);
        assertEq(token.balanceOf(recoveryOperator), 100 * UNIT);
        assertEq(token.balanceOf(treasury), 0);

        _fund(address(token), UNIT);
        token.revokeRole(recoveryRole, recoveryOperator);
        vm.prank(recoveryOperator);
        _expectMissingRole(recoveryOperator, recoveryRole);
        token.recoverERC20(IERC20(address(token)), alice, UNIT);
    }

    function testBridgeMinterCannotBeTheDefaultAdmin() public {
        // The administrator is a contract here, so it passes every other check the setter applies.
        assertEq(token.defaultAdmin(), address(this));
        assertGt(address(this).code.length, 0);

        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.AdminCannotBeBridgeMinter.selector, address(this)));
        token.proposeBridgeMinter(address(this));
        assertEq(token.getBridgeMinter(), bridgeMinter, "minter unchanged");

        // The restriction follows the administrator rather than a fixed address: once the role has
        // moved on, the former administrator is an ordinary contract again.
        address newAdmin = address(new BridgeMinterMock());
        token.beginDefaultAdminTransfer(newAdmin);
        (, uint48 schedule) = token.pendingDefaultAdmin();
        vm.warp(uint256(schedule) + 1);
        vm.prank(newAdmin);
        token.acceptDefaultAdminTransfer();

        vm.prank(newAdmin);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.AdminCannotBeBridgeMinter.selector, newAdmin));
        token.proposeBridgeMinter(newAdmin);

        vm.prank(newAdmin);
        token.appointBridgeMinter(address(this));
        assertEq(token.getBridgeMinter(), address(this));
    }

    function testTokenItselfCannotReceiveABridgeMint() public {
        // A bridge mint to the token is a silent sink that strands a completed transfer until someone
        // notices.
        vm.prank(bridgeMinter);
        vm.expectPartialRevert(FortisNetToken.InvalidAddress.selector);
        token.mintForBridge(
            BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 7, address(token), UNIT, 0
        );
        assertEq(token.balanceOf(address(token)), 0);
    }

    /// @dev `mintForBridge` writes its record and source-burn key before `_mint` runs, so a revert in
    ///      `_mint` (here the local cap) must roll both back and leave the same identifiers retryable.
    function testBridgeMintRevertRollsBackItsRecordsAndCanBeRetried() public {
        bytes32 sourceBurnId = token.computeSourceBurnId(SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 7);
        _fund(alice, token.MAX_SUPPLY() - token.totalSupply());

        vm.prank(bridgeMinter);
        vm.expectPartialRevert(FortisNetToken.CapExceeded.selector);
        token.mintForBridge(BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 7, bob, 100 * UNIT, 0);
        assertEq(token.getBridgeMintRecords(BRIDGE_TRANSFER_ID).sourceBurnReference, bytes32(0));
        assertEq(token.bridgeMintTransferIdsBySourceBurn(sourceBurnId), bytes32(0));
        assertEq(token.balanceOf(bob), 0);

        // Free headroom and retry with the identifiers the revert released.
        vm.prank(alice);
        token.burn(100 * UNIT);
        vm.prank(bridgeMinter);
        token.mintForBridge(BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 7, bob, 100 * UNIT, 0);
        assertEq(token.balanceOf(bob), 100 * UNIT);
        assertEq(token.bridgeMintTransferIdsBySourceBurn(sourceBurnId), BRIDGE_TRANSFER_ID);
    }

    function testConstructorWithZeroInitialSupplyMintsNothing() public {
        vm.recordLogs();
        FortisNetToken deployed = new FortisNetToken(address(this), 0);
        assertEq(deployed.totalSupply(), 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != FortisNetToken.GenesisMint.selector, "no GenesisMint for zero");
            assertTrue(logs[i].topics[0] != IERC20.Transfer.selector, "no Transfer for zero");
        }
    }

    function testGenesisMintCreditsTheAdminAndEmitsGenesisMint() public {
        address admin = makeAddr("genesisAdmin");
        vm.expectEmit(true, true, true, true);
        emit IERC20.Transfer(address(0), admin, 500 * UNIT);
        vm.expectEmit(true, false, false, true);
        emit FortisNetToken.GenesisMint(admin, 500 * UNIT);
        FortisNetToken deployed = new FortisNetToken(admin, 500 * UNIT);

        assertEq(deployed.totalSupply(), 500 * UNIT);
        assertEq(deployed.balanceOf(admin), 500 * UNIT);
    }

    function testGenesisMintCanTakeTheWholeCapButNotMore() public {
        uint256 cap = token.MAX_SUPPLY();
        FortisNetToken full = new FortisNetToken(address(this), cap);
        assertEq(full.totalSupply(), cap);

        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.CapExceeded.selector, cap + 1, cap));
        new FortisNetToken(address(this), cap + 1);
    }

    /// @dev Issuance after deployment is bridge-only: not even the administrator can mint.
    function testTokenHasNoAdministrativeMint() public {
        uint256 supply = token.totalSupply();
        (bool ok,) = address(token).call(abi.encodeWithSignature("mint(address,uint256)", bob, UNIT));
        assertFalse(ok, "an administrative mint entry point exists");
        assertEq(token.totalSupply(), supply);
    }

    /// The bridge pause role is bootstrapped on the deploying administrator. The documented first
    /// governance operation hands it to an emergency Safe and removes it from the administrator,
    /// which then keeps resume authority only.
    function testAdminHandsOffEmergencyPauseRoleAfterDeployment() public {
        address emergency = makeAddr("emergencySafe");
        bytes32 bridgePauseRole = token.BRIDGE_MINTER_PAUSE_ROLE();
        assertTrue(token.hasRole(bridgePauseRole, address(this)), "bootstrapped on the administrator");

        token.grantRole(bridgePauseRole, emergency);
        token.renounceRole(bridgePauseRole, address(this));

        vm.prank(emergency);
        token.pauseBridge();
        assertTrue(token.isBridgePaused());

        _expectMissingRole(address(this), bridgePauseRole);
        token.pauseBridge();
        vm.prank(emergency);
        _expectMissingRole(emergency, adminRole);
        token.unpauseBridge();

        token.unpauseBridge();
        assertFalse(token.isBridgePaused());
    }

    /// The treasury holds FEE_EXEMPT_ROLE by construction of `setTreasury`, which is half of the
    /// recovery gate, so it must never also hold RECOVERY_ROLE, in either order of operations.
    function testTreasuryCanNeverHoldRecoveryRole() public {
        bytes32 recoveryRole = token.RECOVERY_ROLE();
        token.setTreasury(treasury);

        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.TreasuryCannotHoldRecoveryRole.selector, treasury));
        token.grantRole(recoveryRole, treasury);
        assertFalse(token.hasRole(recoveryRole, treasury));

        // An unauthorized caller still sees the ordinary access-control error first.
        vm.prank(alice);
        _expectMissingRole(alice, adminRole);
        token.grantRole(recoveryRole, treasury);

        // The reverse order: an existing recovery operator cannot be appointed treasury...
        address operator = makeAddr("recoveryOperator");
        token.grantRole(recoveryRole, operator);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.TreasuryCannotHoldRecoveryRole.selector, operator));
        token.setTreasury(operator);

        // ...which includes the administrator, since it holds RECOVERY_ROLE from construction.
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.TreasuryCannotHoldRecoveryRole.selector, address(this)));
        token.setTreasury(address(this));

        // Once the role is gone the appointment goes through, and other roles are unaffected.
        token.revokeRole(recoveryRole, operator);
        token.setTreasury(operator);
        token.grantRole(token.BRIDGE_MINTER_PAUSE_ROLE(), operator);
        assertEq(token.getTreasury(), operator);
    }

    function testBridgeMinterCannotBeTheTokenItself() public {
        // It has code, so the contract check alone would accept it, but it can never call back in.
        vm.expectPartialRevert(FortisNetToken.InvalidAddress.selector);
        token.proposeBridgeMinter(address(token));
        assertEq(token.getBridgeMinter(), bridgeMinter);
    }

    function testBridgeMintDoesNotEmitGenesisMint() public {
        vm.recordLogs();
        vm.prank(bridgeMinter);
        token.mintForBridge(BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 7, bob, 100 * UNIT, 0);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertGt(logs.length, 0, "no logs recorded; the loop below would pass vacuously");
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != FortisNetToken.GenesisMint.selector);
        }
    }

    function testQuoteTransferMatchesWhatTheRecipientActuallyReceives() public {
        token.setTreasury(treasury);
        token.setTransferFee(token.MAX_FEE_BPS());

        (uint256 net, uint256 fee) = token.quoteTransfer(alice, bob, 100 * UNIT);
        assertEq(net, 98 * UNIT);
        assertEq(fee, 2 * UNIT);

        uint256 treasuryBefore = token.balanceOf(treasury);
        vm.prank(alice);
        token.transfer(bob, 100 * UNIT);
        assertEq(token.balanceOf(bob), net);
        assertEq(token.balanceOf(treasury) - treasuryBefore, fee);
    }

    function testQuoteTransferReflectsExemptionsTreasuryLegsAndRounding() public {
        token.setTreasury(treasury);
        token.setTransferFee(token.MAX_FEE_BPS());

        // Rounds down exactly as `_update` does.
        (uint256 net, uint256 fee) = token.quoteTransfer(alice, bob, 49);
        assertEq(net, 49);
        assertEq(fee, 0);

        // Either party being fee exempt removes the fee.
        token.grantRole(token.FEE_EXEMPT_ROLE(), bob);
        (net, fee) = token.quoteTransfer(alice, bob, 100 * UNIT);
        assertEq(net, 100 * UNIT);
        assertEq(fee, 0);
        token.revokeRole(token.FEE_EXEMPT_ROLE(), bob);

        // Treasury legs are never charged.
        (, fee) = token.quoteTransfer(alice, treasury, 100 * UNIT);
        assertEq(fee, 0);
        (, fee) = token.quoteTransfer(treasury, bob, 100 * UNIT);
        assertEq(fee, 0);

        // Mints and burns are never charged.
        (net, fee) = token.quoteTransfer(address(0), bob, 100 * UNIT);
        assertEq(net, 100 * UNIT);
        assertEq(fee, 0);
        (net, fee) = token.quoteTransfer(alice, address(0), 100 * UNIT);
        assertEq(net, 100 * UNIT);
        assertEq(fee, 0);

        // With the fee disabled the quote is the identity.
        token.setTransferFee(0);
        (net, fee) = token.quoteTransfer(alice, bob, 100 * UNIT);
        assertEq(net, 100 * UNIT);
        assertEq(fee, 0);
    }

    function testQuoteTransferRejectsValuesAboveTheLocalCap() public {
        token.setTreasury(treasury);
        token.setTransferFee(token.MAX_FEE_BPS());
        uint256 cap = token.MAX_SUPPLY();

        (uint256 net, uint256 fee) = token.quoteTransfer(alice, bob, cap);
        assertEq(fee, cap * token.MAX_FEE_BPS() / token.BPS_DENOMINATOR());
        assertEq(net + fee, cap);

        vm.expectRevert(FortisNetToken.InvalidAmount.selector);
        token.quoteTransfer(alice, bob, cap + 1);

        vm.expectRevert(FortisNetToken.InvalidAmount.selector);
        token.quoteTransfer(alice, bob, type(uint256).max);
    }

    function testFuzzQuoteTransferAgreesWithTheTransferItself(uint96 rawValue, uint16 rawFeeBps) public {
        uint256 value = bound(rawValue, 0, 1_000 * UNIT);
        token.setTreasury(treasury);
        token.setTransferFee(bound(rawFeeBps, 0, token.MAX_FEE_BPS()));

        (uint256 net, uint256 fee) = token.quoteTransfer(alice, bob, value);
        assertEq(net + fee, value, "quote must conserve value");

        vm.prank(alice);
        token.transfer(bob, value);
        assertEq(token.balanceOf(bob), net);
        assertEq(token.balanceOf(treasury), fee);
    }

    function testRecoverAccidentallySentFnt() public {
        vm.prank(alice);
        token.transfer(address(token), 10 * UNIT);

        token.recoverERC20(IERC20(address(token)), bob, 10 * UNIT);
        assertEq(token.balanceOf(bob), 10 * UNIT);
    }

    function testNativeTransfersAreRejected() public {
        vm.deal(address(this), 1 ether);
        (bool success,) = address(token).call{value: 1 ether}("");

        assertFalse(success);
        assertEq(address(token).balance, 0);
    }

    function testDefaultAdminTransferRequiresDelayAndAcceptance() public {
        address newAdmin = makeAddr("newAdmin");
        token.beginDefaultAdminTransfer(newAdmin);

        (address pendingAdmin, uint48 schedule) = token.pendingDefaultAdmin();
        assertEq(pendingAdmin, newAdmin);
        assertEq(token.defaultAdmin(), address(this));

        vm.prank(newAdmin);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControlDefaultAdminRules.AccessControlEnforcedDefaultAdminDelay.selector, schedule
            )
        );
        token.acceptDefaultAdminTransfer();

        vm.warp(uint256(schedule) + 1);
        token.revokeRole(token.RECOVERY_ROLE(), address(this));
        token.revokeRole(token.FEE_EXEMPT_ROLE(), address(this));
        token.revokeRole(token.BRIDGE_MINTER_PAUSE_ROLE(), address(this));
        vm.prank(newAdmin);
        token.acceptDefaultAdminTransfer();

        assertEq(token.defaultAdmin(), newAdmin);
        assertTrue(token.hasRole(token.DEFAULT_ADMIN_ROLE(), newAdmin));
        assertFalse(token.hasRole(token.DEFAULT_ADMIN_ROLE(), address(this)));
    }

    // ------------------------------------------------------------------------
    // ADMINISTRATOR HANDOVER
    // ------------------------------------------------------------------------

    function testHandoverStripsTheOutgoingAdminAndGrantsNothingToTheIncomingOne() public {
        token.setTreasury(treasury);
        address newAdmin = makeAddr("newAdmin");
        // Listed in the order `_acceptDefaultAdminTransfer` revokes them, because the expected
        // `RoleRevoked` events below must appear in that order.
        bytes32[3] memory operational =
            [token.BRIDGE_MINTER_PAUSE_ROLE(), token.RECOVERY_ROLE(), token.FEE_EXEMPT_ROLE()];
        for (uint256 i; i < operational.length; ++i) {
            assertTrue(token.hasRole(operational[i], address(this)), "bootstrap role missing before handover");
        }

        token.beginDefaultAdminTransfer(newAdmin);
        (, uint48 schedule) = token.pendingDefaultAdmin();
        vm.warp(uint256(schedule) + 1);

        // Every strip is an ordinary `RoleRevoked` sent by the accepting administrator, so monitors
        // see the clean-up without a new event type.
        for (uint256 i; i < operational.length; ++i) {
            vm.expectEmit(true, true, true, true, address(token));
            emit IAccessControl.RoleRevoked(operational[i], address(this), newAdmin);
        }
        vm.prank(newAdmin);
        token.acceptDefaultAdminTransfer();

        assertEq(token.defaultAdmin(), newAdmin);
        for (uint256 i; i < operational.length; ++i) {
            assertFalse(token.hasRole(operational[i], address(this)), "outgoing admin kept an operational role");
            assertFalse(token.hasRole(operational[i], newAdmin), "operational role was copied to the incoming admin");
        }
        // The bridge minter is not part of the administrator's set and is left alone, and someone
        // else's handover does not touch the treasury's own exemption.
        assertTrue(token.hasRole(minterRole, bridgeMinter));
        assertEq(token.getBridgeMinter(), bridgeMinter);
        assertTrue(token.hasRole(token.FEE_EXEMPT_ROLE(), treasury));

        // The stripped key is an ordinary account now: it can no longer halt bridge minting.
        _expectMissingRole(address(this), token.BRIDGE_MINTER_PAUSE_ROLE());
        token.pauseBridge();
    }

    function testHandoverKeepsTheExemptionWhenTheOutgoingAdminIsTheTreasury() public {
        bytes32 feeExemptRole = token.FEE_EXEMPT_ROLE();
        // The administrator can only become treasury once it no longer holds `RECOVERY_ROLE`.
        token.renounceRole(token.RECOVERY_ROLE(), address(this));
        token.setTreasury(address(this));
        token.setTransferFee(token.MAX_FEE_BPS());

        address newAdmin = makeAddr("newAdmin");
        token.beginDefaultAdminTransfer(newAdmin);
        (, uint48 schedule) = token.pendingDefaultAdmin();
        vm.warp(uint256(schedule) + 1);
        vm.prank(newAdmin);
        token.acceptDefaultAdminTransfer();

        // Stripped of everything except the exemption a live treasury must keep.
        assertFalse(token.hasRole(token.RECOVERY_ROLE(), address(this)));
        assertFalse(token.hasRole(token.BRIDGE_MINTER_PAUSE_ROLE(), address(this)));
        assertTrue(token.hasRole(feeExemptRole, address(this)), "the live treasury must stay exempt");
        assertEq(token.getTreasury(), address(this));
        (, uint256 fee) = token.quoteTransfer(alice, address(this), 100 * UNIT);
        assertEq(fee, 0);
    }

    function testHandoverToTheCurrentAdminStripsNothing() public {
        token.beginDefaultAdminTransfer(address(this));
        (, uint48 schedule) = token.pendingDefaultAdmin();
        vm.warp(uint256(schedule) + 1);
        token.acceptDefaultAdminTransfer();

        assertEq(token.defaultAdmin(), address(this));
        assertTrue(token.hasRole(token.RECOVERY_ROLE(), address(this)));
        assertTrue(token.hasRole(token.FEE_EXEMPT_ROLE(), address(this)));
        assertTrue(token.hasRole(token.BRIDGE_MINTER_PAUSE_ROLE(), address(this)));
    }

    function testHandoverRefusesABridgeMinterSuccessorWhenScheduled() public {
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.AdminCannotBeBridgeMinter.selector, bridgeMinter));
        token.beginDefaultAdminTransfer(bridgeMinter);

        (address pendingAdmin,) = token.pendingDefaultAdmin();
        assertEq(pendingAdmin, address(0), "no transfer may have been scheduled");

        // A renounce schedules the zero address, which the check cannot match even while the
        // minter is unset too.
        token.clearBridgeMinter();
        token.beginDefaultAdminTransfer(address(0));
        (, uint48 schedule) = token.pendingDefaultAdmin();
        assertGt(schedule, 0);
        token.cancelDefaultAdminTransfer();
    }

    function testAdminAndBridgeMinterSeparationHoldsInBothOrders() public {
        address candidate = address(new BridgeMinterMock());

        // Schedule the candidate as administrator, then try to make it the minter.
        token.beginDefaultAdminTransfer(candidate);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.AdminCannotBeBridgeMinter.selector, candidate));
        token.proposeBridgeMinter(candidate);
        token.cancelDefaultAdminTransfer();

        // Make it the minter, then try to schedule it as administrator.
        token.appointBridgeMinter(candidate);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.AdminCannotBeBridgeMinter.selector, candidate));
        token.beginDefaultAdminTransfer(candidate);

        // Disabling the minter stays possible while a renounce is scheduled: zero never matches.
        token.beginDefaultAdminTransfer(address(0));
        token.clearBridgeMinter();
        assertEq(token.getBridgeMinter(), address(0));
    }

    // ------------------------------------------------------------------------
    // SMALL GUARDS
    // ------------------------------------------------------------------------

    function testBridgeMintRejectsTheLocalChainAsSource() public {
        // The source of a mint on this chain is never this chain; a match is a misconfigured bridge.
        // The registry refuses the local chain, so its ID can only ever read as unregistered.
        uint64 localChainId = uint64(block.chainid);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.InvalidChainId.selector, localChainId));
        token.proposeChain(localChainId, ChainTypes.EVM);

        vm.prank(bridgeMinter);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.ChainNotRegistered.selector, localChainId));
        token.mintForBridge(BRIDGE_TRANSFER_ID, localChainId, SOURCE_BURN_TRANSACTION_HASH, 7, bob, 100 * UNIT, 0);
        assertEq(token.totalSupply(), 1_000 * UNIT);
    }

    function testConstructorReportsTheInitialBridgeMintLimit() public {
        // A log-only reconstruction of the limit would otherwise miss its genesis value.
        vm.expectEmit(false, false, false, true);
        emit FortisNetToken.MaxBridgeMintAmountUpdated(0, 1_000_000 * UNIT);
        new FortisNetToken(address(this), 0);
    }

    function testRecoveryRefusesTheTokenItselfAsRecipient() public {
        _fund(address(token), 10 * UNIT);
        vm.expectRevert(FortisNetToken.InvalidAddress.selector);
        token.recoverERC20(IERC20(address(token)), address(token), 10 * UNIT);

        RecoverableERC20Mock foreign = new RecoverableERC20Mock();
        foreign.mint(address(token), 10 * UNIT);
        vm.expectRevert(FortisNetToken.InvalidAddress.selector);
        token.recoverERC20(IERC20(address(foreign)), address(token), 10 * UNIT);

        // Both balances are still there for a real recovery.
        assertEq(token.balanceOf(address(token)), 10 * UNIT);
        assertEq(foreign.balanceOf(address(token)), 10 * UNIT);
    }

    // ------------------------------------------------------------------------
    // BRIDGE MINTER FEE EXEMPTION
    // ------------------------------------------------------------------------

    function testBridgeMinterGainsFeeExemptRoleAndLosesItWhenReplaced() public {
        bytes32 feeExemptRole = token.FEE_EXEMPT_ROLE();
        // `setUp` already appointed `bridgeMinter`; a fresh token shows the before state.
        FortisNetToken fresh = new FortisNetToken(address(this), 0);
        assertFalse(fresh.hasRole(feeExemptRole, bridgeMinter), "not exempt before appointment");
        fresh.appointBridgeMinter(bridgeMinter);
        assertTrue(fresh.hasRole(feeExemptRole, bridgeMinter), "exempt once appointed");

        assertTrue(token.hasRole(feeExemptRole, bridgeMinter));

        // Replacement releases the old minter's exemption and grants the new one's, both as ordinary
        // role events in the order the setter performs them.
        address secondBridgeMinter = address(new BridgeMinterMock());
        token.proposeBridgeMinter(secondBridgeMinter);
        vm.warp(block.timestamp + token.CONFIG_DELAY());
        vm.expectEmit(true, true, true, true, address(token));
        emit IAccessControl.RoleRevoked(feeExemptRole, bridgeMinter, address(this));
        vm.expectEmit(true, true, true, true, address(token));
        emit IAccessControl.RoleGranted(feeExemptRole, secondBridgeMinter, address(this));
        token.activateBridgeMinter();
        assertFalse(token.hasRole(feeExemptRole, bridgeMinter), "replaced minter must lose the exemption");
        assertTrue(token.hasRole(feeExemptRole, secondBridgeMinter));

        // Disabling bridge minting releases it too.
        token.clearBridgeMinter();
        assertFalse(token.hasRole(feeExemptRole, secondBridgeMinter));
    }

    /// @dev The property the exemption exists for: the bridge is a transfer party on the lock and
    ///      refund legs, and neither may be taxed while it is the appointed minter.
    function testBridgeMinterExemptionMakesTransfersToAndFromTheBridgeFeeFree() public {
        token.setTreasury(treasury);
        token.setTransferFee(token.MAX_FEE_BPS());

        // Into the bridge, as on lock.
        (uint256 net, uint256 fee) = token.quoteTransfer(alice, bridgeMinter, 100 * UNIT);
        assertEq(net, 100 * UNIT);
        assertEq(fee, 0);
        vm.prank(alice);
        token.transfer(bridgeMinter, 100 * UNIT);
        assertEq(token.balanceOf(bridgeMinter), 100 * UNIT);
        assertEq(token.balanceOf(treasury), 0);

        // Out of the bridge, as on refund.
        (net, fee) = token.quoteTransfer(bridgeMinter, alice, 100 * UNIT);
        assertEq(net, 100 * UNIT);
        assertEq(fee, 0);
        vm.prank(bridgeMinter);
        token.transfer(alice, 100 * UNIT);
        assertEq(token.balanceOf(alice), 1_000 * UNIT);
        assertEq(token.balanceOf(treasury), 0);

        // Once it is no longer the minter, the same account is an ordinary fee-paying holder.
        token.clearBridgeMinter();
        vm.prank(alice);
        token.transfer(bridgeMinter, 100 * UNIT);
        assertEq(token.balanceOf(bridgeMinter), 98 * UNIT);
        assertEq(token.balanceOf(treasury), 2 * UNIT);
    }

    function testTheLiveBridgeMinterCannotLoseItsExemption() public {
        bytes32 feeExemptRole = token.FEE_EXEMPT_ROLE();

        // Neither the administrator nor the minter itself can remove it while it is the minter.
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.BridgeMinterMustStayFeeExempt.selector, bridgeMinter));
        token.revokeRole(feeExemptRole, bridgeMinter);
        vm.prank(bridgeMinter);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.BridgeMinterMustStayFeeExempt.selector, bridgeMinter));
        token.renounceRole(feeExemptRole, bridgeMinter);

        // Authorisation is still checked first, so outsiders see the ordinary errors.
        vm.prank(alice);
        _expectMissingRole(alice, adminRole);
        token.revokeRole(feeExemptRole, bridgeMinter);
        vm.prank(alice);
        vm.expectRevert(IAccessControl.AccessControlBadConfirmation.selector);
        token.renounceRole(feeExemptRole, bridgeMinter);
        assertTrue(token.hasRole(feeExemptRole, bridgeMinter));

        // Replacement is the one path that moves it. The former minter is then an ordinary account
        // whose exemption the administrator manages freely.
        token.appointBridgeMinter(address(new BridgeMinterMock()));
        assertFalse(token.hasRole(feeExemptRole, bridgeMinter));
        token.grantRole(feeExemptRole, bridgeMinter);
        token.revokeRole(feeExemptRole, bridgeMinter);
        assertFalse(token.hasRole(feeExemptRole, bridgeMinter));
    }

    function testReplacingTheBridgeMinterRevokesTheExemptionUnconditionally() public {
        bytes32 feeExemptRole = token.FEE_EXEMPT_ROLE();

        // An account that was granted the exemption independently and is then appointed minter for
        // a while, mirroring `testReplacingTheTreasuryRevokesTheExemptionUnconditionally`.
        address settlement = address(new BridgeMinterMock());
        token.grantRole(feeExemptRole, settlement);
        token.appointBridgeMinter(settlement);
        token.appointBridgeMinter(bridgeMinter);

        // The release does not care that the account held the role before it was ever the minter.
        // This is why an account that needs the exemption for another purpose must not be appointed.
        assertFalse(token.hasRole(feeExemptRole, settlement), "exemption should have been released");

        // It is visible in the logs and undone with an ordinary grant.
        token.grantRole(feeExemptRole, settlement);
        assertTrue(token.hasRole(feeExemptRole, settlement));
    }

    /// @dev An account may be treasury and minter at once. Leaving one office must not strip the
    ///      exemption the other still requires, and the lock names whichever office is checked first.
    function testExemptionOutlivesOneOfficeWhileTheOtherIsStillHeld() public {
        bytes32 feeExemptRole = token.FEE_EXEMPT_ROLE();

        // Minter first, then also treasury. Leaving the minter office keeps the exemption.
        token.setTreasury(bridgeMinter);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.TreasuryMustStayFeeExempt.selector, bridgeMinter));
        token.revokeRole(feeExemptRole, bridgeMinter);
        address secondBridgeMinter = address(new BridgeMinterMock());
        token.appointBridgeMinter(secondBridgeMinter);
        assertTrue(token.hasRole(feeExemptRole, bridgeMinter), "still the treasury, must stay exempt");
        token.setTreasury(treasury);
        assertFalse(token.hasRole(feeExemptRole, bridgeMinter), "left both offices");

        // Treasury first, then also minter. Leaving the treasury office keeps the exemption.
        address both = address(new BridgeMinterMock());
        token.setTreasury(both);
        token.appointBridgeMinter(both);
        token.setTreasury(treasury);
        assertTrue(token.hasRole(feeExemptRole, both), "still the minter, must stay exempt");
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.BridgeMinterMustStayFeeExempt.selector, both));
        token.revokeRole(feeExemptRole, both);
        token.clearBridgeMinter();
        assertFalse(token.hasRole(feeExemptRole, both), "left both offices");
    }

    function testBridgeMinterCanNeverHoldRecoveryRole() public {
        bytes32 recoveryRole = token.RECOVERY_ROLE();

        // Granting the other half of the recovery gate to the live minter is refused, after the
        // ordinary authorisation check.
        vm.expectRevert(
            abi.encodeWithSelector(FortisNetToken.BridgeMinterCannotHoldRecoveryRole.selector, bridgeMinter)
        );
        token.grantRole(recoveryRole, bridgeMinter);
        vm.prank(alice);
        _expectMissingRole(alice, adminRole);
        token.grantRole(recoveryRole, bridgeMinter);
        assertFalse(token.hasRole(recoveryRole, bridgeMinter));

        // And a candidate that already holds it cannot be appointed until it gives it up.
        address candidate = address(new BridgeMinterMock());
        token.grantRole(recoveryRole, candidate);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.BridgeMinterCannotHoldRecoveryRole.selector, candidate));
        token.proposeBridgeMinter(candidate);
        assertEq(token.getBridgeMinter(), bridgeMinter);

        token.revokeRole(recoveryRole, candidate);
        token.appointBridgeMinter(candidate);
        assertEq(token.getBridgeMinter(), candidate);
        assertTrue(token.hasRole(token.FEE_EXEMPT_ROLE(), candidate));
    }

    // ------------------------------------------------------------------------
    // TREASURY FEE EXEMPTION
    // ------------------------------------------------------------------------

    function testTreasuryGainsFeeExemptRoleAndLosesItWhenReplaced() public {
        bytes32 feeExemptRole = token.FEE_EXEMPT_ROLE();
        assertFalse(token.hasRole(feeExemptRole, treasury));

        token.setTreasury(treasury);
        assertTrue(token.hasRole(feeExemptRole, treasury), "treasury must be exempt");

        address replacement = makeAddr("replacementTreasury");
        token.setTreasury(replacement);
        assertFalse(token.hasRole(feeExemptRole, treasury), "old treasury must lose the exemption");
        assertTrue(token.hasRole(feeExemptRole, replacement));

        // Clearing the treasury releases it too.
        token.setTreasury(address(0));
        assertFalse(token.hasRole(feeExemptRole, replacement));
    }

    function testTreasuryExemptionMatchesTheFeeArithmetic() public {
        token.setTreasury(treasury);
        token.setTransferFee(token.MAX_FEE_BPS());
        _fund(treasury, 100 * UNIT);

        // Exempt in both directions by role alone; `_transferFeeFor` has no address check.
        (uint256 net, uint256 fee) = token.quoteTransfer(treasury, bob, 100 * UNIT);
        assertEq(net, 100 * UNIT);
        assertEq(fee, 0);

        vm.prank(treasury);
        token.transfer(bob, 100 * UNIT);
        assertEq(token.balanceOf(bob), 100 * UNIT);
        assertEq(token.balanceOf(treasury), 0);
    }

    function testReplacingTheTreasuryRevokesTheExemptionUnconditionally() public {
        bytes32 feeExemptRole = token.FEE_EXEMPT_ROLE();

        // An account that was granted the exemption independently, for example a settlement contract
        // that must move exact amounts, and is then appointed treasury for a while.
        address settlement = makeAddr("settlement");
        token.grantRole(feeExemptRole, settlement);
        token.setTreasury(settlement);
        token.setTreasury(treasury);

        // The revocation is unconditional: it does not matter that the account held the role before
        // it was ever the treasury. This is why an account that needs the exemption for another
        // purpose must not be appointed treasury. (The administrator cannot be: it holds RECOVERY_ROLE,
        // which `setTreasury` refuses, so its recovery capability cannot be lost this way.)
        assertFalse(token.hasRole(feeExemptRole, settlement), "exemption should have been revoked");

        // It is visible in the logs and undone with an ordinary grant.
        token.grantRole(feeExemptRole, settlement);
        assertTrue(token.hasRole(feeExemptRole, settlement));
    }

    /// @dev A treasury without its exemption would pay its own fee to itself: value would be
    ///      conserved, but `quoteTransfer` and `BridgeMintRecord.recipientAmount` would understate
    ///      what it receives. The state is therefore made unreachable rather than tolerated.
    function testTheLiveTreasuryCannotLoseItsExemption() public {
        bytes32 feeExemptRole = token.FEE_EXEMPT_ROLE();
        token.setTreasury(treasury);
        token.setTransferFee(token.MAX_FEE_BPS());

        // Neither the administrator nor the treasury itself can remove it while it is the treasury.
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.TreasuryMustStayFeeExempt.selector, treasury));
        token.revokeRole(feeExemptRole, treasury);
        vm.prank(treasury);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.TreasuryMustStayFeeExempt.selector, treasury));
        token.renounceRole(feeExemptRole, treasury);

        // Authorisation is still checked first, so outsiders see the ordinary errors.
        vm.prank(alice);
        _expectMissingRole(alice, adminRole);
        token.revokeRole(feeExemptRole, treasury);
        vm.prank(alice);
        vm.expectRevert(IAccessControl.AccessControlBadConfirmation.selector);
        token.renounceRole(feeExemptRole, treasury);

        assertTrue(token.hasRole(feeExemptRole, treasury));
        // So a quote can never disagree with what the treasury receives, in either direction.
        (uint256 net, uint256 fee) = token.quoteTransfer(alice, treasury, 100 * UNIT);
        assertEq(net, 100 * UNIT);
        assertEq(fee, 0);
        vm.prank(alice);
        token.transfer(treasury, 100 * UNIT);
        assertEq(token.balanceOf(treasury), 100 * UNIT);

        // Replacement is the one path that moves it. The former treasury is then an ordinary
        // account whose exemption the administrator manages freely.
        address replacement = makeAddr("replacementTreasury");
        token.setTreasury(replacement);
        assertFalse(token.hasRole(feeExemptRole, treasury));
        token.grantRole(feeExemptRole, treasury);
        token.revokeRole(feeExemptRole, treasury);
        assertFalse(token.hasRole(feeExemptRole, treasury));
    }

    function testTreasuryExemptionIsIdempotentAcrossRepeatedConfiguration() public {
        bytes32 feeExemptRole = token.FEE_EXEMPT_ROLE();
        address other = makeAddr("otherTreasury");

        token.setTreasury(treasury);
        token.setTreasury(other);
        token.setTreasury(treasury);

        assertTrue(token.hasRole(feeExemptRole, treasury));
        assertFalse(token.hasRole(feeExemptRole, other));
    }

    // ------------------------------------------------------------------------
    // ALLOWANCE PATHS
    // ------------------------------------------------------------------------

    function testTransferFromSpendsTheGrossAllowanceWhileTheRecipientReceivesTheNet() public {
        address carol = makeAddr("carol");
        token.setTreasury(treasury);
        token.setTransferFee(token.MAX_FEE_BPS());

        vm.prank(alice);
        token.approve(bob, 100 * UNIT);

        (uint256 quotedNet, uint256 quotedFee) = token.quoteTransfer(alice, carol, 100 * UNIT);
        vm.prank(bob);
        assertTrue(token.transferFrom(alice, carol, 100 * UNIT));

        // The allowance is consumed at the GROSS amount while only the NET amount is delivered.
        // An integration that approves exactly what it intends to deliver comes up short by the fee.
        assertEq(token.allowance(alice, bob), 0);
        assertEq(token.balanceOf(carol), quotedNet);
        assertEq(token.balanceOf(carol), 98 * UNIT);
        assertEq(token.balanceOf(treasury), quotedFee);
        assertEq(token.balanceOf(alice), 900 * UNIT);
        assertEq(token.totalSupply(), 1_000 * UNIT);
    }

    function testTransferFromRespectsAllowanceAndInfiniteApprovalIsNotConsumed() public {
        address carol = makeAddr("carol");
        token.setTreasury(treasury);
        token.setTransferFee(token.MAX_FEE_BPS());

        vm.prank(alice);
        token.approve(bob, 50 * UNIT);
        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSignature("ERC20InsufficientAllowance(address,uint256,uint256)", bob, 50 * UNIT, 100 * UNIT)
        );
        token.transferFrom(alice, carol, 100 * UNIT);

        vm.prank(alice);
        token.approve(bob, type(uint256).max);
        vm.prank(bob);
        token.transferFrom(alice, carol, 100 * UNIT);
        assertEq(token.allowance(alice, bob), type(uint256).max);
        assertEq(token.balanceOf(carol), 98 * UNIT);
    }

    function testPermitThenTransferFromDeliversTheNetAmount() public {
        address permitOwner = vm.addr(PERMIT_PRIVATE_KEY);
        address carol = makeAddr("carol");
        token.setTreasury(treasury);
        token.setTransferFee(token.MAX_FEE_BPS());
        _fund(permitOwner, 100 * UNIT);

        uint256 deadline = block.timestamp + 1 days;
        (uint8 v, bytes32 r, bytes32 s) = _signPermit(PERMIT_PRIVATE_KEY, permitOwner, bob, 100 * UNIT, deadline);
        token.permit(permitOwner, bob, 100 * UNIT, deadline, v, r, s);

        vm.prank(bob);
        token.transferFrom(permitOwner, carol, 100 * UNIT);

        assertEq(token.balanceOf(carol), 98 * UNIT);
        assertEq(token.balanceOf(treasury), 2 * UNIT);
        assertEq(token.balanceOf(permitOwner), 0);
        assertEq(token.allowance(permitOwner, bob), 0);
    }

    function testFeeExemptSenderMakesTransferFromDeliverTheFullAmount() public {
        address carol = makeAddr("carol");
        token.setTreasury(treasury);
        token.setTransferFee(token.MAX_FEE_BPS());
        token.grantRole(token.FEE_EXEMPT_ROLE(), alice);

        vm.prank(alice);
        token.approve(bob, 100 * UNIT);
        vm.prank(bob);
        token.transferFrom(alice, carol, 100 * UNIT);

        assertEq(token.balanceOf(carol), 100 * UNIT);
        assertEq(token.balanceOf(treasury), 0);
    }

    function testFuzzTransferFromConservesValueAndAllowance(uint96 rawValue, uint16 rawFeeBps) public {
        address carol = makeAddr("carol");
        uint256 value = bound(rawValue, 0, 1_000 * UNIT);
        token.setTreasury(treasury);
        token.setTransferFee(bound(rawFeeBps, 0, token.MAX_FEE_BPS()));

        vm.prank(alice);
        token.approve(bob, value);
        (uint256 net, uint256 fee) = token.quoteTransfer(alice, carol, value);

        vm.prank(bob);
        token.transferFrom(alice, carol, value);

        assertEq(net + fee, value, "net + fee must equal the gross amount");
        assertEq(token.balanceOf(carol), net);
        assertEq(token.balanceOf(treasury), fee);
        assertEq(token.balanceOf(alice), 1_000 * UNIT - value, "sender is debited the gross amount");
        assertEq(token.allowance(alice, bob), 0, "allowance is spent at the gross amount");
        assertEq(token.totalSupply(), 1_000 * UNIT);
    }

    function testBurnAndBurnFromAreNeverCharged() public {
        token.setTreasury(treasury);
        token.setTransferFee(token.MAX_FEE_BPS());

        vm.prank(alice);
        token.burn(100 * UNIT);
        assertEq(token.totalSupply(), 900 * UNIT);
        assertEq(token.balanceOf(treasury), 0);

        vm.prank(alice);
        token.approve(bob, 100 * UNIT);
        vm.prank(bob);
        token.burnFrom(alice, 100 * UNIT);

        assertEq(token.totalSupply(), 800 * UNIT);
        assertEq(token.balanceOf(alice), 800 * UNIT);
        assertEq(token.allowance(alice, bob), 0);
        assertEq(token.balanceOf(treasury), 0);
    }

    function _mintForBridge(address recipient, uint128 amount)
        internal
        returns (uint256 recipientAmount, uint256 feeAmount)
    {
        vm.prank(bridgeMinter);
        return token.mintForBridge(
            BRIDGE_TRANSFER_ID, SOURCE_CHAIN_ID, SOURCE_BURN_TRANSACTION_HASH, 7, recipient, amount, 0
        );
    }

    function _signPermit(uint256 privateKey, address owner, address spender, uint256 value, uint256 deadline)
        internal
        view
        returns (uint8 v, bytes32 r, bytes32 s)
    {
        bytes32 permitTypeHash =
            keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");
        bytes32 structHash = keccak256(abi.encode(permitTypeHash, owner, spender, value, token.nonces(owner), deadline));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", token.DOMAIN_SEPARATOR(), structHash));
        return vm.sign(privateKey, digest);
    }
}

contract BridgeMinterMock {}

contract RecoverableERC20Mock is ERC20 {
    constructor() ERC20("Recoverable Token", "RVT") {}

    function mint(address recipient, uint256 amount) external {
        _mint(recipient, amount);
    }
}
