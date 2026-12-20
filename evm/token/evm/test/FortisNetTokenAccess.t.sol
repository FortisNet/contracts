// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Test} from "forge-std/Test.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {IAccessControlDefaultAdminRules} from
    "@openzeppelin/contracts/access/extensions/IAccessControlDefaultAdminRules.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {FortisNetToken} from "../src/FortisNetToken.sol";
import {TokenConfig} from "./helpers/TokenConfig.sol";
import {ChainTypes} from "../src/ChainTypes.sol";

using TokenConfig for FortisNetToken;

/// @dev Negative tests organised systematically rather than per feature. Two families:
///      - access control: every role-gated entry point called by an account without the role, with
///        the exact revert data asserted, plus cross-role checks that one operational role never
///        grants another's powers;
///      - malformed calldata: values too wide for their declared type, dirty address words, bool
///        words other than 0/1, truncated calldata and unknown selectors, all of which the ABI
///        decoder must reject before any code of the token runs.
///      Every case also asserts that no state changed.
contract FortisNetTokenAccessTest is Test {
    struct PrivilegedCall {
        string name;
        bytes data;
        bytes32 role;
    }

    FortisNetToken internal token;
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal treasury = makeAddr("treasury");
    address internal bridgeMinter;
    address internal spareBridge;

    uint128 internal constant UNIT = 10 ** 6;
    bytes32 internal constant TRANSFER_ID = keccak256("transfer");
    bytes32 internal constant BURN_TX = keccak256("burn");

    // Resolved once so no external call sits between a prank or expectRevert and the call under test.
    bytes32 internal adminRole;
    bytes32 internal minterRole;
    bytes32 internal bridgePauseRole;
    bytes32 internal recoveryRole;
    bytes32 internal feeExemptRole;

    function setUp() public {
        token = new FortisNetToken(address(this), 1_000 * UNIT);
        token.transfer(alice, 1_000 * UNIT);
        bridgeMinter = address(new AccessBridgeMock());
        spareBridge = address(new AccessBridgeMock());
        token.appointBridgeMinter(bridgeMinter);
        token.setTreasury(treasury);
        token.registerChainAfterDelay(1, ChainTypes.EVM);

        adminRole = token.DEFAULT_ADMIN_ROLE();
        minterRole = token.BRIDGE_MINTER_ROLE();
        bridgePauseRole = token.BRIDGE_MINTER_PAUSE_ROLE();
        recoveryRole = token.RECOVERY_ROLE();
        feeExemptRole = token.FEE_EXEMPT_ROLE();
    }

    function _expectMissingRole(address account, bytes32 role) internal {
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, account, role));
    }

    // ------------------------------------------------------------------------
    // ACCESS CONTROL MATRIX
    // ------------------------------------------------------------------------

    /// @dev Every role-gated entry point of the token, with the role its first check demands. Kept
    ///      in one place so adding a privileged function without adding it here is visible in review.
    function _privilegedCalls() internal view returns (PrivilegedCall[] memory calls) {
        calls = new PrivilegedCall[](27);
        uint256 i;
        // DEFAULT_ADMIN_ROLE
        calls[i++] = PrivilegedCall(
            "proposeBridgeMinter", abi.encodeCall(FortisNetToken.proposeBridgeMinter, (spareBridge)), adminRole
        );
        calls[i++] = PrivilegedCall(
            "cancelBridgeMinterProposal", abi.encodeCall(FortisNetToken.cancelBridgeMinterProposal, ()), bridgePauseRole
        );
        calls[i++] =
            PrivilegedCall("clearBridgeMinter", abi.encodeCall(FortisNetToken.clearBridgeMinter, ()), adminRole);
        calls[i++] = PrivilegedCall(
            "setMaxBridgeMintAmount", abi.encodeCall(FortisNetToken.setMaxBridgeMintAmount, (UNIT)), adminRole
        );
        calls[i++] = PrivilegedCall(
            "proposeMaxBridgeMintAmount",
            abi.encodeCall(FortisNetToken.proposeMaxBridgeMintAmount, (2_000_000 * UNIT)),
            adminRole
        );
        // Cancelling is open to the emergency pauser too, so an outsider is refused naming that role.
        calls[i++] = PrivilegedCall(
            "cancelMaxBridgeMintAmountProposal",
            abi.encodeCall(FortisNetToken.cancelMaxBridgeMintAmountProposal, ()),
            bridgePauseRole
        );
        calls[i++] = PrivilegedCall("unpauseBridge", abi.encodeCall(FortisNetToken.unpauseBridge, ()), adminRole);
        calls[i++] = PrivilegedCall("setTreasury", abi.encodeCall(FortisNetToken.setTreasury, (bob)), adminRole);
        calls[i++] = PrivilegedCall("setTransferFee", abi.encodeCall(FortisNetToken.setTransferFee, (1)), adminRole);
        calls[i++] = PrivilegedCall("setBridgeFee", abi.encodeCall(FortisNetToken.setBridgeFee, (1)), adminRole);
        calls[i++] = PrivilegedCall(
            "grantRole(BRIDGE_MINTER_PAUSE)",
            abi.encodeCall(FortisNetToken.grantRole, (bridgePauseRole, bob)),
            adminRole
        );
        // The three guarded grant/revoke paths run the role-admin check before their own refusal.
        calls[i++] = PrivilegedCall(
            "grantRole(BRIDGE_MINTER)", abi.encodeCall(FortisNetToken.grantRole, (minterRole, bob)), adminRole
        );
        calls[i++] = PrivilegedCall(
            "grantRole(RECOVERY, treasury)",
            abi.encodeCall(FortisNetToken.grantRole, (recoveryRole, treasury)),
            adminRole
        );
        calls[i++] = PrivilegedCall(
            "revokeRole(BRIDGE_MINTER_PAUSE)",
            abi.encodeCall(FortisNetToken.revokeRole, (bridgePauseRole, address(this))),
            adminRole
        );
        calls[i++] = PrivilegedCall(
            "revokeRole(BRIDGE_MINTER)",
            abi.encodeCall(FortisNetToken.revokeRole, (minterRole, bridgeMinter)),
            adminRole
        );
        calls[i++] = PrivilegedCall(
            "revokeRole(FEE_EXEMPT, treasury)",
            abi.encodeCall(FortisNetToken.revokeRole, (feeExemptRole, treasury)),
            adminRole
        );
        calls[i++] = PrivilegedCall(
            "revokeRole(FEE_EXEMPT, minter)",
            abi.encodeCall(FortisNetToken.revokeRole, (feeExemptRole, bridgeMinter)),
            adminRole
        );
        calls[i++] = PrivilegedCall(
            "beginDefaultAdminTransfer",
            abi.encodeCall(IAccessControlDefaultAdminRules.beginDefaultAdminTransfer, (bob)),
            adminRole
        );
        calls[i++] = PrivilegedCall(
            "cancelDefaultAdminTransfer",
            abi.encodeCall(IAccessControlDefaultAdminRules.cancelDefaultAdminTransfer, ()),
            adminRole
        );
        calls[i++] = PrivilegedCall(
            "changeDefaultAdminDelay",
            abi.encodeCall(IAccessControlDefaultAdminRules.changeDefaultAdminDelay, (uint48(1 days))),
            adminRole
        );
        calls[i++] = PrivilegedCall(
            "rollbackDefaultAdminDelay",
            abi.encodeCall(IAccessControlDefaultAdminRules.rollbackDefaultAdminDelay, ()),
            adminRole
        );
        // BRIDGE_MINTER_ROLE
        calls[i++] = PrivilegedCall(
            "mintForBridge",
            abi.encodeCall(FortisNetToken.mintForBridge, (TRANSFER_ID, 1, BURN_TX, 7, bob, UNIT, 0)),
            minterRole
        );
        calls[i++] = PrivilegedCall(
            "burnForBridge", abi.encodeCall(FortisNetToken.burnForBridge, (TRANSFER_ID, 1, UNIT)), minterRole
        );
        // Chain registry: registration is administrative and permanent.
        calls[i++] = PrivilegedCall(
            "proposeChain", abi.encodeCall(FortisNetToken.proposeChain, (8453, ChainTypes.EVM)), adminRole
        );
        calls[i++] = PrivilegedCall(
            "cancelChainProposal", abi.encodeCall(FortisNetToken.cancelChainProposal, (8453)), bridgePauseRole
        );
        // BRIDGE_MINTER_PAUSE_ROLE
        calls[i++] = PrivilegedCall("pauseBridge", abi.encodeCall(FortisNetToken.pauseBridge, ()), bridgePauseRole);
        // RECOVERY_ROLE is the first of the two recovery gates, so it is the one an outsider hits.
        calls[i++] = PrivilegedCall(
            "recoverERC20",
            abi.encodeCall(FortisNetToken.recoverERC20, (IERC20(address(token)), bob, UNIT)),
            recoveryRole
        );
        assertEq(i, calls.length, "matrix size out of date");
    }

    function _assertAllRejected(address caller) internal {
        PrivilegedCall[] memory calls = _privilegedCalls();
        uint256 supply = token.totalSupply();
        for (uint256 i; i < calls.length; ++i) {
            vm.prank(caller);
            (bool ok, bytes memory ret) = address(token).call(calls[i].data);
            assertFalse(ok, string.concat(calls[i].name, ": call from an account without the role succeeded"));
            assertEq(
                ret,
                abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, caller, calls[i].role),
                string.concat(calls[i].name, ": unexpected revert data")
            );
        }
        // Nothing observable moved.
        assertEq(token.totalSupply(), supply);
        assertFalse(token.isBridgePaused());
        assertEq(token.getBridgeMinter(), bridgeMinter);
        assertEq(token.getTreasury(), treasury);
        assertEq(token.getTransferFee(), 0);
        assertEq(token.getBridgeFee(), 0);
        assertEq(token.getMaxBridgeMintAmount(), token.DEFAULT_MAX_BRIDGE_MINT_AMOUNT());
        (address pendingAdmin,) = token.pendingDefaultAdmin();
        assertEq(pendingAdmin, address(0));
        assertTrue(token.hasRole(bridgePauseRole, address(this)));
        assertTrue(token.hasRole(minterRole, bridgeMinter));
        assertTrue(token.hasRole(feeExemptRole, treasury));
        assertTrue(token.hasRole(feeExemptRole, bridgeMinter));
    }

    function testEveryRoleGatedEntryPointRejectsAnAccountWithoutTheRole() public {
        _assertAllRejected(alice);
        // Holding an unrelated role (the treasury is fee-exempt by office) grants none of these.
        _assertAllRejected(treasury);
    }

    function testFuzzEveryRoleGatedEntryPointRejectsAnyUnprivilegedCaller(address caller) public {
        assumeNotZeroAddress(caller);
        assumeNotPrecompile(caller);
        assumeNotForgeAddress(caller);
        // Excludes the administrator (this test), the token and the bridge mocks, all of which have code.
        vm.assume(caller.code.length == 0);
        _assertAllRejected(caller);
    }

    /// @dev One operational role never carries another's powers, and the asymmetric stop holds: a
    ///      bridge pauser can halt but not resume, and only the bridge can issue for the bridge.
    function testOperationalRolesDoNotLeakIntoEachOther() public {
        address bridgePauser = makeAddr("bridgePauser");
        address recoveryOnly = makeAddr("recoveryOnly");
        address exemptOnly = makeAddr("exemptOnly");
        token.grantRole(bridgePauseRole, bridgePauser);
        token.grantRole(recoveryRole, recoveryOnly);
        token.grantRole(feeExemptRole, exemptOnly);

        // BRIDGE_MINTER_PAUSE_ROLE: may stop bridge minting, may not resume it, configures nothing.
        vm.prank(bridgePauser);
        token.pauseBridge();
        assertTrue(token.isBridgePaused());
        vm.prank(bridgePauser);
        _expectMissingRole(bridgePauser, adminRole);
        token.unpauseBridge();
        vm.prank(bridgePauser);
        _expectMissingRole(bridgePauser, adminRole);
        token.setTransferFee(1);
        token.unpauseBridge();

        // BRIDGE_MINTER_ROLE: issues for the bridge only; no administrative or emergency power.
        vm.prank(bridgeMinter);
        _expectMissingRole(bridgeMinter, bridgePauseRole);
        token.pauseBridge();
        vm.prank(bridgeMinter);
        _expectMissingRole(bridgeMinter, adminRole);
        token.setBridgeFee(1);

        // DEFAULT_ADMIN_ROLE: everything administrative, but never the bridge's own issuance or burn.
        _expectMissingRole(address(this), minterRole);
        token.mintForBridge(TRANSFER_ID, 1, BURN_TX, 7, bob, UNIT, 0);
        _expectMissingRole(address(this), minterRole);
        token.burnForBridge(TRANSFER_ID, 1, UNIT);

        // recoverERC20 needs both halves of its gate; each half alone is refused, naming the other.
        vm.prank(alice);
        token.transfer(address(token), UNIT);
        vm.prank(recoveryOnly);
        _expectMissingRole(recoveryOnly, feeExemptRole);
        token.recoverERC20(IERC20(address(token)), bob, UNIT);
        vm.prank(exemptOnly);
        _expectMissingRole(exemptOnly, recoveryRole);
        token.recoverERC20(IERC20(address(token)), bob, UNIT);
        // And the two accounts that are exempt by office can never be handed the other half.
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.TreasuryCannotHoldRecoveryRole.selector, treasury));
        token.grantRole(recoveryRole, treasury);
        vm.expectRevert(
            abi.encodeWithSelector(FortisNetToken.BridgeMinterCannotHoldRecoveryRole.selector, bridgeMinter)
        );
        token.grantRole(recoveryRole, bridgeMinter);

        assertEq(token.balanceOf(address(token)), UNIT, "nothing was recovered");
        assertEq(token.balanceOf(bob), 0);
    }

    function testOnlyThePendingAdminCanAcceptAndOnlyTheHolderCanRenounce() public {
        // With nothing scheduled, nobody is the pending administrator.
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControlDefaultAdminRules.AccessControlInvalidDefaultAdmin.selector, alice)
        );
        token.acceptDefaultAdminTransfer();

        token.beginDefaultAdminTransfer(bob);
        (, uint48 schedule) = token.pendingDefaultAdmin();
        vm.warp(uint256(schedule) + 1);
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControlDefaultAdminRules.AccessControlInvalidDefaultAdmin.selector, alice)
        );
        token.acceptDefaultAdminTransfer();
        // Not even the outgoing administrator can accept on the successor's behalf.
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControlDefaultAdminRules.AccessControlInvalidDefaultAdmin.selector, address(this)
            )
        );
        token.acceptDefaultAdminTransfer();
        assertEq(token.defaultAdmin(), address(this));
        token.cancelDefaultAdminTransfer();

        // Renouncing is strictly self-service.
        vm.prank(alice);
        vm.expectRevert(IAccessControl.AccessControlBadConfirmation.selector);
        token.renounceRole(bridgePauseRole, address(this));
        vm.prank(alice);
        vm.expectRevert(IAccessControl.AccessControlBadConfirmation.selector);
        token.renounceRole(feeExemptRole, treasury);
        vm.prank(alice);
        vm.expectRevert(IAccessControl.AccessControlBadConfirmation.selector);
        token.renounceRole(minterRole, bridgeMinter);
        assertTrue(token.hasRole(bridgePauseRole, address(this)));
        assertTrue(token.hasRole(feeExemptRole, treasury));
        assertTrue(token.hasRole(minterRole, bridgeMinter));
    }

    // ------------------------------------------------------------------------
    // MALFORMED CALLDATA
    // ------------------------------------------------------------------------

    /// @dev ABI decoding failures revert with empty data before any code of the token runs, so the
    ///      assertion is: the call fails, carries no revert data, and changed nothing.
    function _assertAbiRejected(address caller, bytes memory data, string memory name) internal {
        uint256 supply = token.totalSupply();
        uint256 aliceBalance = token.balanceOf(alice);
        uint256 bobBalance = token.balanceOf(bob);
        vm.prank(caller);
        (bool ok, bytes memory ret) = address(token).call(data);
        assertFalse(ok, string.concat(name, ": malformed calldata was accepted"));
        assertEq(ret.length, 0, string.concat(name, ": a decoder failure carries no revert data"));
        assertEq(token.totalSupply(), supply, name);
        assertEq(token.balanceOf(alice), aliceBalance, name);
        assertEq(token.balanceOf(bob), bobBalance, name);
    }

    function _truncate(bytes memory data, uint256 bytesToDrop) internal pure returns (bytes memory out) {
        out = new bytes(data.length - bytesToDrop);
        for (uint256 i; i < out.length; ++i) {
            out[i] = data[i];
        }
    }

    function testUnknownSelectorsAndEmptyCalldataAreRejected() public {
        _assertAbiRejected(alice, hex"deadbeef", "unknown selector");
        _assertAbiRejected(alice, abi.encodeWithSelector(bytes4(keccak256("mint(address)")), bob), "wrong signature");
        _assertAbiRejected(address(this), abi.encodeWithSelector(bytes4(keccak256("burn()"))), "wrong arity");
        // No receive or fallback: plain calls with no data fail like calls with value do.
        _assertAbiRejected(alice, "", "empty calldata");
    }

    function testTruncatedCalldataIsRejectedBeforeAnyStateChange() public {
        bytes[] memory calls = new bytes[](5);
        address[] memory callers = new address[](5);
        calls[0] = abi.encodeCall(FortisNetToken.setMaxBridgeMintAmount, (UNIT));
        callers[0] = address(this);
        calls[1] = abi.encodeCall(IERC20.transfer, (bob, UNIT));
        callers[1] = alice;
        calls[2] = abi.encodeCall(FortisNetToken.mintForBridge, (TRANSFER_ID, 1, BURN_TX, 7, bob, UNIT, 0));
        callers[2] = bridgeMinter;
        calls[3] = abi.encodeCall(FortisNetToken.burnForBridge, (TRANSFER_ID, 1, UNIT));
        callers[3] = bridgeMinter;
        calls[4] = abi.encodeCall(FortisNetToken.setTreasury, (bob));
        callers[4] = address(this);

        for (uint256 i; i < calls.length; ++i) {
            // Missing the last byte of the last argument, and missing the whole last argument.
            _assertAbiRejected(callers[i], _truncate(calls[i], 1), "one byte short");
            _assertAbiRejected(callers[i], _truncate(calls[i], 32), "one word short");
            // A bare selector with every argument missing.
            _assertAbiRejected(callers[i], _truncate(calls[i], calls[i].length - 4), "arguments missing");
        }
        assertEq(token.getTreasury(), treasury);
    }

    function testValuesTooWideForTheirDeclaredTypeAreRejectedByTheAbiDecoder() public {
        uint256 above64 = uint256(type(uint64).max) + 1;
        uint256 above32 = uint256(type(uint32).max) + 1;
        uint256 above128 = uint256(type(uint128).max) + 1;
        bytes4 mintSel = FortisNetToken.mintForBridge.selector;
        bytes4 keySel = FortisNetToken.computeSourceBurnId.selector;

        _assertAbiRejected(
            bridgeMinter,
            abi.encodeWithSelector(mintSel, TRANSFER_ID, above64, BURN_TX, uint256(7), bob, uint256(UNIT), uint256(0)),
            "sourceChainId above uint64"
        );
        _assertAbiRejected(
            bridgeMinter,
            abi.encodeWithSelector(mintSel, TRANSFER_ID, uint256(1), BURN_TX, above32, bob, uint256(UNIT), uint256(0)),
            "sourceBurnIndex above uint32"
        );
        _assertAbiRejected(
            bridgeMinter,
            abi.encodeWithSelector(mintSel, TRANSFER_ID, uint256(1), BURN_TX, uint256(7), bob, above128, uint256(0)),
            "grossAmount above uint128"
        );
        _assertAbiRejected(
            bridgeMinter,
            abi.encodeWithSelector(mintSel, TRANSFER_ID, uint256(1), BURN_TX, uint256(7), bob, uint256(UNIT), above128),
            "minimumRecipientAmount above uint128"
        );
        _assertAbiRejected(
            bridgeMinter,
            abi.encodeWithSelector(FortisNetToken.burnForBridge.selector, TRANSFER_ID, uint256(1), above128),
            "burnForBridge amount above uint128"
        );
        _assertAbiRejected(
            alice,
            abi.encodeWithSelector(keySel, above64, BURN_TX, uint256(7)),
            "computeSourceBurnId chain above uint64"
        );
        _assertAbiRejected(
            alice,
            abi.encodeWithSelector(keySel, uint256(1), BURN_TX, above32),
            "computeSourceBurnId log index above uint32"
        );
        _assertAbiRejected(
            address(this),
            abi.encodeWithSelector(
                IAccessControlDefaultAdminRules.changeDefaultAdminDelay.selector, uint256(type(uint48).max) + 1
            ),
            "delay above uint48"
        );

        // The same call with every value at its maximum decodes, so the rejections above are about
        // width alone and not about the values being large.
        (bool ok, bytes memory ret) = address(token).call(
            abi.encodeWithSelector(keySel, uint256(type(uint64).max), BURN_TX, uint256(type(uint32).max))
        );
        assertTrue(ok);
        assertEq(abi.decode(ret, (bytes32)), token.computeSourceBurnId(type(uint64).max, BURN_TX, type(uint32).max));
    }

    function testDirtyAddressWordsAreRejectedByTheAbiDecoder() public {
        // An address occupies the low 20 bytes of its word. Any set bit above them is invalid and
        // must not be masked into a different, valid-looking address.
        bytes32 dirtyBob = bytes32(uint256(uint160(bob)) | (uint256(1) << 160));
        bytes32 dirtySpare = bytes32(uint256(uint160(spareBridge)) | (uint256(0xff) << 248));
        bytes32 dirtyToken = bytes32(uint256(uint160(address(token))) | (uint256(1) << 200));

        _assertAbiRejected(alice, abi.encodeWithSelector(IERC20.transfer.selector, dirtyBob, uint256(UNIT)), "transfer");
        _assertAbiRejected(alice, abi.encodeWithSelector(IERC20.approve.selector, dirtyBob, uint256(UNIT)), "approve");
        _assertAbiRejected(
            bob,
            abi.encodeWithSelector(IERC20.transferFrom.selector, dirtyBob, bob, uint256(UNIT)),
            "transferFrom owner"
        );
        _assertAbiRejected(
            address(this), abi.encodeWithSelector(FortisNetToken.setTreasury.selector, dirtyBob), "setTreasury"
        );
        _assertAbiRejected(
            address(this),
            abi.encodeWithSelector(FortisNetToken.proposeBridgeMinter.selector, dirtySpare),
            "proposeBridgeMinter"
        );
        _assertAbiRejected(
            address(this),
            abi.encodeWithSelector(FortisNetToken.recoverERC20.selector, dirtyToken, bob, uint256(UNIT)),
            "recoverERC20 token"
        );
        _assertAbiRejected(
            address(this),
            abi.encodeWithSelector(FortisNetToken.grantRole.selector, bridgePauseRole, dirtyBob),
            "grantRole account"
        );
        _assertAbiRejected(
            address(this),
            abi.encodeWithSelector(IAccessControlDefaultAdminRules.beginDefaultAdminTransfer.selector, dirtyBob),
            "beginDefaultAdminTransfer"
        );
        _assertAbiRejected(
            bridgeMinter,
            abi.encodeWithSelector(
                FortisNetToken.mintForBridge.selector,
                TRANSFER_ID,
                uint256(1),
                BURN_TX,
                uint256(7),
                dirtyBob,
                uint256(UNIT),
                uint256(0)
            ),
            "mintForBridge recipient"
        );
        assertEq(token.getTreasury(), treasury);
        assertEq(token.getBridgeMinter(), bridgeMinter);
        assertFalse(token.hasRole(bridgePauseRole, bob));
    }

    /// @dev What the decoder cannot do. The ABI carries no type information at runtime: a string
    ///      passed where a number or an address is expected is not a decoding error, because the
    ///      decoder reads the string's offset word (0x40) as the value and ignores the tail. No
    ///      contract can detect this. The width, range and address checks above are the whole of
    ///      what the decoder enforces; the typed ABI on the client side is what keeps a string out
    ///      of a number field.
    function testAStringWhereANumberOrAddressIsExpectedIsNotDetectableOnChain() public {
        vm.prank(alice);
        (bool ok,) = address(token).call(abi.encodeWithSelector(IERC20.approve.selector, bob, "100"));
        assertTrue(ok, "the decoder cannot see that a string was meant");
        assertEq(token.allowance(alice, bob), 0x40, "the string's offset word was read as the amount");

        vm.prank(alice);
        (ok,) = address(token).call(abi.encodeWithSelector(IERC20.approve.selector, "bob", uint256(UNIT)));
        assertTrue(ok);
        assertEq(token.allowance(alice, address(0x40)), UNIT, "the string's offset word was read as the spender");
    }

    // ------------------------------------------------------------------------
    // INVALID ADDRESSES AND OUT-OF-POLICY VALUES
    // ------------------------------------------------------------------------

    function testZeroAndSelfAddressesAreRejectedWhereverTheyWouldStrandValue() public {
        bytes memory invalidAddress = abi.encodeWithSelector(FortisNetToken.InvalidAddress.selector);

        // The zero address.
        vm.expectRevert(invalidAddress);
        token.recoverERC20(IERC20(address(0)), bob, UNIT);
        vm.expectRevert(invalidAddress);
        token.recoverERC20(IERC20(address(token)), address(0), UNIT);
        vm.prank(bridgeMinter);
        vm.expectRevert(invalidAddress);
        token.mintForBridge(TRANSFER_ID, 1, BURN_TX, 7, address(0), UNIT, 0);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InvalidReceiver.selector, address(0)));
        token.transfer(address(0), UNIT);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InvalidSpender.selector, address(0)));
        token.approve(address(0), UNIT);

        // The token contract itself.
        vm.expectRevert(invalidAddress);
        token.setTreasury(address(token));
        vm.expectRevert(invalidAddress);
        token.proposeBridgeMinter(address(token));
        vm.expectRevert(invalidAddress);
        token.recoverERC20(IERC20(address(token)), address(token), UNIT);
        vm.prank(bridgeMinter);
        vm.expectRevert(invalidAddress);
        token.mintForBridge(TRANSFER_ID, 1, BURN_TX, 7, address(token), UNIT, 0);

        // An externally owned account is not a bridge; code is checked when the proposal activates.
        token.proposeBridgeMinter(alice);
        vm.warp(block.timestamp + token.CONFIG_DELAY());
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.BridgeMinterMustBeContract.selector, alice));
        token.activateBridgeMinter();

        assertEq(token.totalSupply(), 1_000 * UNIT);
        assertEq(token.getTreasury(), treasury);
        assertEq(token.getBridgeMinter(), bridgeMinter);
    }

    function testOutOfPolicyValuesAreRejectedWithTheirSpecificErrors() public {
        uint256 maxFee = token.MAX_FEE_BPS();
        uint256 cap = token.MAX_SUPPLY();

        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.FeeTooHigh.selector, maxFee + 1, maxFee));
        token.setTransferFee(maxFee + 1);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.FeeTooHigh.selector, type(uint256).max, maxFee));
        token.setBridgeFee(type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.InvalidBridgeMintLimit.selector, 0));
        token.setMaxBridgeMintAmount(0);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.InvalidBridgeMintLimit.selector, cap + 1));
        token.proposeMaxBridgeMintAmount(cap + 1);

        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.CapExceeded.selector, cap + 1, cap));
        new FortisNetToken(address(this), cap + 1);
        vm.expectRevert(FortisNetToken.InvalidAmount.selector);
        token.quoteTransfer(alice, bob, cap + 1);
        vm.expectRevert(FortisNetToken.InvalidAmount.selector);
        token.recoverERC20(IERC20(address(token)), bob, 0);

        vm.prank(bridgeMinter);
        vm.expectRevert(FortisNetToken.InvalidAmount.selector);
        token.mintForBridge(TRANSFER_ID, 1, BURN_TX, 7, bob, 0, 0);
        vm.prank(bridgeMinter);
        vm.expectRevert(FortisNetToken.InvalidAmount.selector);
        token.burnForBridge(TRANSFER_ID, 1, 0);

        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                IERC20Errors.ERC20InsufficientBalance.selector, alice, 1_000 * UNIT, 1_000 * UNIT + 1
            )
        );
        token.transfer(bob, 1_000 * UNIT + 1);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, bob, 0, UNIT));
        token.transferFrom(alice, bob, UNIT);

        assertEq(token.totalSupply(), 1_000 * UNIT);
        assertEq(token.getTransferFee(), 0);
        assertEq(token.getBridgeFee(), 0);
        assertEq(token.getMaxBridgeMintAmount(), token.DEFAULT_MAX_BRIDGE_MINT_AMOUNT());
    }
}

contract AccessBridgeMock {}
