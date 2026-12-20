// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FortisNetToken} from "../src/FortisNetToken.sol";
import {HTLCEscrow} from "../src/HTLCEscrow.sol";

contract HTLCEscrowTest is Test {
    FortisNetToken internal token;
    HTLCEscrow internal escrow;
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    bytes32 internal preimage = keccak256("secret");
    bytes32 internal hashlock;
    uint256 internal constant UNIT = 10 ** 6;

    function setUp() public {
        token = new FortisNetToken(address(this), 1_000 * UNIT);
        token.transfer(alice, 1_000 * UNIT);
        escrow = new HTLCEscrow(address(this));
        hashlock = sha256(abi.encodePacked(preimage));
        vm.prank(alice);
        token.approve(address(escrow), type(uint256).max);
    }

    function testTokenEscrowClaim() public {
        uint64 expiry = uint64(block.timestamp + 1 days);
        vm.prank(alice);
        bytes32 escrowId = escrow.lockToken(IERC20(address(token)), bob, 100 * UNIT, hashlock, expiry);

        vm.prank(bob);
        escrow.claim(escrowId, preimage);

        assertEq(token.balanceOf(bob), 100 * UNIT);
        (,,,,,, HTLCEscrow.Status status) = escrow.escrows(escrowId);
        assertEq(uint256(status), uint256(HTLCEscrow.Status.Claimed));
    }

    function testTokenEscrowRefundAfterExpiry() public {
        uint64 expiry = uint64(block.timestamp + 1 hours);
        vm.prank(alice);
        bytes32 escrowId = escrow.lockToken(IERC20(address(token)), bob, 100 * UNIT, hashlock, expiry);

        vm.warp(expiry);
        vm.prank(alice);
        escrow.refund(escrowId);

        assertEq(token.balanceOf(alice), 1_000 * UNIT);
    }

    function testNativeEscrowClaim() public {
        uint64 expiry = uint64(block.timestamp + 1 days);
        bytes32 escrowId = escrow.lockNative{value: 1 ether}(bob, hashlock, expiry);

        vm.prank(bob);
        escrow.claim(escrowId, preimage);
        assertEq(bob.balance, 1 ether);
    }

    function testRecoveryCannotTouchReservedFunds() public {
        uint64 expiry = uint64(block.timestamp + 1 days);
        escrow.lockNative{value: 1 ether}(bob, hashlock, expiry);
        vm.expectRevert(HTLCEscrow.NotRecoverable.selector);
        escrow.recoverNative(payable(address(this)), 1 ether);
    }

    function testClaimIsRefusedFromExpiryAndRefundIsRefusedBeforeIt() public {
        uint64 expiry = uint64(block.timestamp + 1 hours);
        vm.prank(alice);
        bytes32 escrowId = escrow.lockToken(IERC20(address(token)), bob, 100 * UNIT, hashlock, expiry);

        vm.prank(alice);
        vm.expectRevert(HTLCEscrow.NotExpired.selector);
        escrow.refund(escrowId);

        // The expiry second belongs to the refund: the claim window has already closed.
        vm.warp(expiry);
        vm.prank(bob);
        vm.expectRevert(HTLCEscrow.Expired.selector);
        escrow.claim(escrowId, preimage);

        vm.prank(alice);
        escrow.refund(escrowId);
        assertEq(token.balanceOf(alice), 1_000 * UNIT);
        assertEq(token.balanceOf(bob), 0);
    }

    // ---------------------------------------------------------------
    // Argument validation
    // ---------------------------------------------------------------

    function testLockRejectsInvalidArguments() public {
        uint64 expiry = uint64(block.timestamp + 1 hours);
        vm.startPrank(alice);
        vm.expectRevert(HTLCEscrow.InvalidAddress.selector);
        escrow.lockToken(IERC20(address(0)), bob, UNIT, hashlock, expiry);
        vm.expectRevert(HTLCEscrow.InvalidAmount.selector);
        escrow.lockToken(IERC20(address(token)), bob, 0, hashlock, expiry);
        vm.expectRevert(HTLCEscrow.InvalidAddress.selector);
        escrow.lockToken(IERC20(address(token)), address(0), UNIT, hashlock, expiry);
        vm.expectRevert(HTLCEscrow.InvalidHashlock.selector);
        escrow.lockToken(IERC20(address(token)), bob, UNIT, bytes32(0), expiry);
        vm.expectRevert(HTLCEscrow.InvalidExpiry.selector);
        escrow.lockToken(IERC20(address(token)), bob, UNIT, hashlock, uint64(block.timestamp));
        vm.stopPrank();

        vm.expectRevert(HTLCEscrow.InvalidAmount.selector);
        escrow.lockNative{value: 0}(bob, hashlock, expiry);
        vm.expectRevert(HTLCEscrow.InvalidAddress.selector);
        escrow.lockNative{value: 1 ether}(address(0), hashlock, expiry);
        assertEq(escrow.reservedNative(), 0);
        assertEq(escrow.reservedToken(address(token)), 0);
    }

    function testConstructorRejectsAZeroAdmin() public {
        // OpenZeppelin rejects the zero administrator before the escrow's own check can run.
        vm.expectRevert();
        new HTLCEscrow(address(0));
    }

    // ---------------------------------------------------------------
    // Claim and refund authorisation
    // ---------------------------------------------------------------

    function testClaimRequiresTheBeneficiaryAndTheRightPreimage() public {
        uint64 expiry = uint64(block.timestamp + 1 hours);
        vm.prank(alice);
        bytes32 escrowId = escrow.lockToken(IERC20(address(token)), bob, 100 * UNIT, hashlock, expiry);

        vm.prank(alice);
        vm.expectRevert(HTLCEscrow.UnauthorizedBeneficiary.selector);
        escrow.claim(escrowId, preimage);

        vm.prank(bob);
        vm.expectRevert(HTLCEscrow.InvalidPreimage.selector);
        escrow.claim(escrowId, keccak256("wrong"));

        vm.prank(bob);
        escrow.claim(escrowId, preimage);
        // Claimed is terminal: no second claim and no refund.
        vm.prank(bob);
        vm.expectRevert(HTLCEscrow.InvalidEscrowStatus.selector);
        escrow.claim(escrowId, preimage);
        vm.warp(expiry);
        vm.prank(alice);
        vm.expectRevert(HTLCEscrow.InvalidEscrowStatus.selector);
        escrow.refund(escrowId);
        assertEq(escrow.reservedToken(address(token)), 0);
    }

    function testRefundRequiresTheDepositor() public {
        uint64 expiry = uint64(block.timestamp + 1 hours);
        vm.prank(alice);
        bytes32 escrowId = escrow.lockToken(IERC20(address(token)), bob, 100 * UNIT, hashlock, expiry);
        vm.warp(expiry);
        vm.prank(bob);
        vm.expectRevert(HTLCEscrow.UnauthorizedBeneficiary.selector);
        escrow.refund(escrowId);
        vm.prank(alice);
        escrow.refund(escrowId);
        vm.expectRevert(HTLCEscrow.InvalidEscrowStatus.selector);
        escrow.claim(escrowId, preimage);
    }

    function testUnknownEscrowIsRefusedEverywhere() public {
        bytes32 unknown = keccak256("unknown");
        vm.expectRevert(HTLCEscrow.InvalidEscrowStatus.selector);
        escrow.claim(unknown, preimage);
        vm.expectRevert(HTLCEscrow.InvalidEscrowStatus.selector);
        escrow.refund(unknown);
    }

    function testNativeEscrowRefundAndEscrowIdsAreUnique() public {
        uint64 expiry = uint64(block.timestamp + 1 hours);
        bytes32 first = escrow.lockNative{value: 1 ether}(bob, hashlock, expiry);
        bytes32 second = escrow.lockNative{value: 1 ether}(bob, hashlock, expiry);
        assertTrue(first != second, "identical parameters still get distinct ids through the nonce");
        assertEq(escrow.reservedNative(), 2 ether);

        vm.warp(expiry);
        uint256 before = address(this).balance;
        escrow.refund(first);
        assertEq(address(this).balance, before + 1 ether);
        assertEq(escrow.reservedNative(), 1 ether);
    }

    // ---------------------------------------------------------------
    // Recovery of surplus only
    // ---------------------------------------------------------------

    function testRecoveryMovesOnlyTheSurplusAboveReservations() public {
        uint64 expiry = uint64(block.timestamp + 1 hours);
        vm.prank(alice);
        escrow.lockToken(IERC20(address(token)), bob, 100 * UNIT, hashlock, expiry);
        vm.prank(alice);
        token.transfer(address(escrow), 5 * UNIT); // stray transfer, not an escrow

        vm.expectRevert(HTLCEscrow.InvalidAddress.selector);
        escrow.recoverERC20(IERC20(address(0)), bob, UNIT);
        vm.expectRevert(HTLCEscrow.InvalidAddress.selector);
        escrow.recoverERC20(IERC20(address(token)), address(0), UNIT);
        vm.expectRevert(HTLCEscrow.NotRecoverable.selector);
        escrow.recoverERC20(IERC20(address(token)), bob, 0);
        vm.expectRevert(HTLCEscrow.NotRecoverable.selector);
        escrow.recoverERC20(IERC20(address(token)), bob, 5 * UNIT + 1);

        vm.prank(bob);
        vm.expectRevert();
        escrow.recoverERC20(IERC20(address(token)), bob, UNIT);

        vm.expectEmit(true, true, true, true, address(escrow));
        emit HTLCEscrow.RecoveredERC20(address(token), bob, 5 * UNIT);
        escrow.recoverERC20(IERC20(address(token)), bob, 5 * UNIT);
        assertEq(token.balanceOf(bob), 5 * UNIT);
        assertEq(token.balanceOf(address(escrow)), 100 * UNIT, "the escrow itself is untouched");

        // Native: a plain transfer is accepted, announced, and recoverable; the escrow is not.
        escrow.lockNative{value: 1 ether}(bob, hashlock, expiry);
        vm.expectEmit(true, true, true, true, address(escrow));
        emit HTLCEscrow.NativeReceived(address(this), 0.5 ether);
        (bool sent,) = address(escrow).call{value: 0.5 ether}("");
        assertTrue(sent);
        vm.expectRevert(HTLCEscrow.InvalidAddress.selector);
        escrow.recoverNative(payable(address(0)), 0.1 ether);
        vm.expectRevert(HTLCEscrow.NotRecoverable.selector);
        escrow.recoverNative(payable(bob), 0.5 ether + 1);
        uint256 before = bob.balance;
        escrow.recoverNative(payable(bob), 0.5 ether);
        assertEq(bob.balance, before + 0.5 ether);
        assertEq(address(escrow).balance, 1 ether);
    }

    function testHashPreimageMatchesTheHashlockRule() public view {
        assertEq(escrow.hashPreimage(preimage), hashlock);
        assertEq(escrow.hashPreimage(preimage), sha256(abi.encodePacked(preimage)));
    }

    receive() external payable {}

    /// @dev The escrow commits to what it actually received, and refuses a lock that received
    ///      nothing, which is what a fully fee-on-transfer or broken token would produce.
    function testLockRefusesATokenThatDeliversNothing() public {
        ZeroTransferToken zero = new ZeroTransferToken();
        vm.expectRevert(HTLCEscrow.InvalidAmount.selector);
        escrow.lockToken(IERC20(address(zero)), bob, UNIT, hashlock, uint64(block.timestamp + 1 hours));
        assertEq(escrow.reservedToken(address(zero)), 0);
    }
}

/// @dev An ERC-20 whose transfers succeed without moving anything: the worst case of a
///      fee-on-transfer token, used to prove the escrow measures rather than trusts.
contract ZeroTransferToken {
    function balanceOf(address) external pure returns (uint256) {
        return 0;
    }

    function transferFrom(address, address, uint256) external pure returns (bool) {
        return true;
    }
}
