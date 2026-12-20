// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Test} from "forge-std/Test.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {FortisNetToken} from "../src/FortisNetToken.sol";
import {TokenConfig} from "./helpers/TokenConfig.sol";
import {ChainTypes} from "../src/ChainTypes.sol";

using TokenConfig for FortisNetToken;

contract FortisNetTokenSecurityTest is Test {
    FortisNetToken internal token;
    address internal owner = makeAddr("owner");
    address internal spender = makeAddr("spender");
    address internal recipient = makeAddr("recipient");
    address internal bridge;
    uint128 internal constant UNIT = 1e6;

    function setUp() public {
        token = new FortisNetToken(address(this), 1_000 * UNIT);
        token.transfer(owner, 1_000 * UNIT);
        bridge = address(new SecurityBridgeMock());
        token.appointBridgeMinter(bridge);
        token.registerChainAfterDelay(1, ChainTypes.EVM);
    }

    function testFuzzSpenderTransferFromConsumesAllowance(bool infinite, uint256 amount) public {
        amount = bound(amount, 1, token.balanceOf(owner));
        uint256 approved = infinite ? type(uint256).max : amount;
        vm.prank(owner);
        token.approve(spender, approved);

        vm.prank(spender);
        assertTrue(token.transferFrom(owner, recipient, amount));
        assertEq(token.balanceOf(owner), 1_000 * UNIT - amount);
        // No fee is configured in this test, so the recipient receives the full amount.
        assertEq(token.balanceOf(recipient), amount);
        assertEq(token.allowance(owner, spender), infinite ? approved : 0);
        assertEq(token.totalSupply(), 1_000 * UNIT);
    }

    function testFuzzOwnerCanBurnWithoutFeesWhileBridgeMintingIsPaused(uint256 amount) public {
        amount = bound(amount, 1, token.balanceOf(owner));
        token.setTreasury(recipient);
        token.setTransferFee(token.MAX_FEE_BPS());
        token.pauseBridge();

        vm.expectEmit(true, true, false, true, address(token));
        emit IERC20.Transfer(owner, address(0), amount);
        vm.prank(owner);
        token.burn(amount);

        assertEq(token.balanceOf(owner), 1_000 * UNIT - amount);
        assertEq(token.totalSupply(), 1_000 * UNIT - amount);
        assertEq(token.balanceOf(recipient), 0);
    }

    function testFuzzBurnFromConsumesAllowanceWithoutFees(bool infinite, uint256 amount) public {
        amount = bound(amount, 1, token.balanceOf(owner));
        uint256 approved = infinite ? type(uint256).max : amount;
        vm.prank(owner);
        token.approve(spender, approved);
        token.setTreasury(recipient);
        token.setTransferFee(token.MAX_FEE_BPS());

        vm.prank(spender);
        token.burnFrom(owner, amount);

        assertEq(token.balanceOf(owner), 1_000 * UNIT - amount);
        assertEq(token.totalSupply(), 1_000 * UNIT - amount);
        assertEq(token.allowance(owner, spender), infinite ? approved : 0);
        assertEq(token.balanceOf(recipient), 0);
    }

    function testBurnFromRequiresAllowance() public {
        vm.expectRevert(
            abi.encodeWithSignature("ERC20InsufficientAllowance(address,uint256,uint256)", spender, 0, UNIT)
        );
        vm.prank(spender);
        token.burnFrom(owner, UNIT);
        assertEq(token.balanceOf(owner), 1_000 * UNIT);
        assertEq(token.totalSupply(), 1_000 * UNIT);
    }

    function testBurnCannotExceedBalanceOrConsumeAllowanceOnFailure() public {
        uint256 balance = token.balanceOf(owner);
        uint256 amount = balance + 1;
        vm.prank(owner);
        token.approve(spender, amount);

        vm.expectRevert(
            abi.encodeWithSignature("ERC20InsufficientBalance(address,uint256,uint256)", owner, balance, amount)
        );
        vm.prank(owner);
        token.burn(amount);
        vm.expectRevert(
            abi.encodeWithSignature("ERC20InsufficientBalance(address,uint256,uint256)", owner, balance, amount)
        );
        vm.prank(spender);
        token.burnFrom(owner, amount);
        assertEq(token.allowance(owner, spender), amount);
        assertEq(token.balanceOf(owner), balance);
        assertEq(token.totalSupply(), balance);
    }

    function testExternalRecoveryRequiresBothRoles() public {
        SecurityRecoveryToken externalToken = new SecurityRecoveryToken();
        externalToken.mint(address(token), UNIT);
        bytes32 recoveryRole = token.RECOVERY_ROLE();
        bytes32 exemptionRole = token.FEE_EXEMPT_ROLE();
        token.grantRole(recoveryRole, spender);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, spender, exemptionRole)
        );
        vm.prank(spender);
        token.recoverERC20(IERC20(address(externalToken)), recipient, UNIT);

        token.grantRole(exemptionRole, spender);
        token.revokeRole(recoveryRole, spender);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, spender, recoveryRole)
        );
        vm.prank(spender);
        token.recoverERC20(IERC20(address(externalToken)), recipient, UNIT);

        token.grantRole(recoveryRole, spender);
        vm.prank(spender);
        token.recoverERC20(IERC20(address(externalToken)), recipient, UNIT);
        assertEq(externalToken.balanceOf(recipient), UNIT);
    }

    function testEmergencyPauserCannotUnpauseButAdminWithoutPauseRoleCan() public {
        token.grantRole(token.BRIDGE_MINTER_PAUSE_ROLE(), spender);
        token.revokeRole(token.BRIDGE_MINTER_PAUSE_ROLE(), address(this));
        vm.prank(spender);
        token.pauseBridge();
        bytes32 adminRole = token.DEFAULT_ADMIN_ROLE();
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, spender, adminRole)
        );
        vm.prank(spender);
        token.unpauseBridge();
        assertTrue(token.isBridgePaused());

        token.unpauseBridge();
        assertFalse(token.isBridgePaused());
    }

    function testBridgeUnpauseThroughTimelockRequiresOperationDelay() public {
        address[] memory operators = new address[](1);
        operators[0] = address(this);
        uint256 delay = token.ADMIN_DELAY();
        TimelockController timelock = new TimelockController(delay, operators, operators, address(0));
        token.grantRole(token.BRIDGE_MINTER_PAUSE_ROLE(), spender);
        token.beginDefaultAdminTransfer(address(timelock));
        (, uint48 schedule) = token.pendingDefaultAdmin();
        _clearBootstrapRoles();
        vm.warp(uint256(schedule) + 1);
        // Accepting on the timelock's behalf isolates the subsequent unpause operation's delay.
        vm.prank(address(timelock));
        token.acceptDefaultAdminTransfer();
        vm.prank(spender);
        token.pauseBridge();

        bytes memory callData = abi.encodeCall(FortisNetToken.unpauseBridge, ());
        bytes32 salt = keccak256("unpause");
        timelock.schedule(address(token), 0, callData, bytes32(0), salt, delay);
        vm.expectRevert();
        timelock.execute(address(token), 0, callData, bytes32(0), salt);
        assertTrue(token.isBridgePaused());
        vm.warp(block.timestamp + delay);
        timelock.execute(address(token), 0, callData, bytes32(0), salt);
        assertFalse(token.isBridgePaused());
    }

    /// @dev Handover strips the outgoing administrator's operational roles inside the acceptance,
    ///      which only the incoming administrator sends, so a lost outgoing key can never block a
    ///      scheduled handover: the property the removed revoke-hook guard used to destroy. A renounce
    ///      to nobody has no acceptance and therefore strips nothing; there is no successor to hand
    ///      clean state to, which is why governance must never renounce while a bridge pauser exists.
    function testFuzzHandoverStripsRetainedRolesOnAcceptanceButNotOnRenounce(uint8 roleIndex, bool renounce) public {
        bytes32[3] memory roles = [token.RECOVERY_ROLE(), token.FEE_EXEMPT_ROLE(), token.BRIDGE_MINTER_PAUSE_ROLE()];
        bytes32 retainedRole = roles[bound(roleIndex, 0, roles.length - 1)];
        address newAdmin = renounce ? address(0) : recipient;
        bytes32 adminRole = token.DEFAULT_ADMIN_ROLE();

        token.beginDefaultAdminTransfer(newAdmin);
        (, uint48 schedule) = token.pendingDefaultAdmin();
        _clearBootstrapRoles();
        token.grantRole(retainedRole, address(this));
        vm.warp(uint256(schedule) + 1);

        // The outgoing administrator never acts again, and the handover still completes.
        vm.prank(renounce ? address(this) : newAdmin);
        if (renounce) token.renounceRole(adminRole, address(this));
        else token.acceptDefaultAdminTransfer();

        assertEq(token.defaultAdmin(), newAdmin);
        assertFalse(token.hasRole(adminRole, address(this)));
        if (renounce) {
            assertTrue(token.hasRole(retainedRole, address(this)), "a renounce has no successor and strips nothing");
        } else {
            assertFalse(token.hasRole(retainedRole, address(this)), "acceptance must strip the retained role");
            assertFalse(token.hasRole(retainedRole, newAdmin), "nothing is copied to the successor");
        }
    }

    /// @dev The liveness property the removed hook used to destroy: a scheduled handover must
    ///      survive the outgoing administrator losing its key, which is the situation the two-step
    ///      transfer exists to rescue.
    function testScheduledHandoverSurvivesLossOfTheOutgoingAdminKey() public {
        token.beginDefaultAdminTransfer(recipient);
        (, uint48 schedule) = token.pendingDefaultAdmin();
        vm.warp(uint256(schedule) + 1);

        // Every bootstrap role is still on the unreachable outgoing administrator.
        assertTrue(token.hasRole(token.BRIDGE_MINTER_PAUSE_ROLE(), address(this)));
        assertTrue(token.hasRole(token.RECOVERY_ROLE(), address(this)));

        vm.prank(recipient);
        token.acceptDefaultAdminTransfer();
        assertEq(token.defaultAdmin(), recipient);

        // And the acceptance itself cleaned up after it: no second transaction, no outgoing key.
        assertFalse(token.hasRole(token.RECOVERY_ROLE(), address(this)));
        assertFalse(token.hasRole(token.BRIDGE_MINTER_PAUSE_ROLE(), address(this)));
        assertFalse(token.hasRole(token.FEE_EXEMPT_ROLE(), address(this)));
    }

    function testAdminDelayChangesAreScheduledAndCanBeRolledBack() public {
        assertEq(token.ADMIN_DELAY(), 2 days);
        assertEq(token.defaultAdminDelay(), 2 days);
        token.changeDefaultAdminDelay(0);
        (uint48 pendingDelay, uint48 schedule) = token.pendingDefaultAdminDelay();
        assertEq(pendingDelay, 0);
        assertEq(schedule, block.timestamp + 2 days);
        assertEq(token.defaultAdminDelay(), 2 days);
        token.rollbackDefaultAdminDelay();
        (, uint48 clearedSchedule) = token.pendingDefaultAdminDelay();
        assertEq(clearedSchedule, 0);
        vm.warp(uint256(schedule) + 1);
        assertEq(token.defaultAdminDelay(), 2 days);

        token.changeDefaultAdminDelay(3 days);
        (, schedule) = token.pendingDefaultAdminDelay();
        assertEq(token.defaultAdminDelay(), 2 days);
        vm.warp(uint256(schedule) + 1);
        assertEq(token.defaultAdminDelay(), 3 days);
    }

    function testPendingAdminHandoverKeepsItsScheduleWhenDelayIsReduced() public {
        token.beginDefaultAdminTransfer(recipient);
        (, uint48 schedule) = token.pendingDefaultAdmin();
        assertEq(schedule, block.timestamp + 2 days);
        token.changeDefaultAdminDelay(0);
        (address pendingAdmin, uint48 pendingSchedule) = token.pendingDefaultAdmin();
        assertEq(pendingAdmin, recipient);
        assertEq(pendingSchedule, schedule);
        _clearBootstrapRoles();
        vm.warp(schedule);
        vm.expectRevert(abi.encodeWithSignature("AccessControlEnforcedDefaultAdminDelay(uint48)", schedule));
        vm.prank(recipient);
        token.acceptDefaultAdminTransfer();
        vm.warp(uint256(schedule) + 1);
        vm.prank(recipient);
        token.acceptDefaultAdminTransfer();
        assertEq(token.defaultAdmin(), recipient);
        assertEq(token.defaultAdminDelay(), 0);
        (uint48 delayAfterTransfer, uint48 delayScheduleAfterTransfer) = token.pendingDefaultAdminDelay();
        assertEq(delayAfterTransfer, 0);
        assertEq(delayScheduleAfterTransfer, 0);
    }

    function testUnauthorizedAccountCannotChangeAdminDelay() public {
        bytes32 adminRole = token.DEFAULT_ADMIN_ROLE();
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, spender, adminRole)
        );
        vm.prank(spender);
        token.changeDefaultAdminDelay(3 days);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, spender, adminRole)
        );
        vm.prank(spender);
        token.rollbackDefaultAdminDelay();
    }

    function testDelegatedEOACannotBecomeBridgeMinter() public {
        uint256 privateKey = 0x7702;
        address delegatedEOA = vm.addr(privateKey);
        vm.attachDelegation(vm.signDelegation(bridge, privateKey));
        assertEq(delegatedEOA.code, abi.encodePacked(hex"ef0100", bridge));
        token.proposeBridgeMinter(delegatedEOA);
        vm.warp(block.timestamp + token.CONFIG_DELAY());
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.BridgeMinterMustNotBeDelegatedEOA.selector, delegatedEOA));
        token.activateBridgeMinter();
        assertEq(token.getBridgeMinter(), bridge);
        assertTrue(token.hasRole(token.BRIDGE_MINTER_ROLE(), bridge));
        assertFalse(token.hasRole(token.BRIDGE_MINTER_ROLE(), delegatedEOA));
    }

    function testFuzzBridgeGetterReturnsStoredRecord(uint64 chainId, uint32 logIndex, uint128 gross) public {
        // Zero and the local chain are the two source chain IDs the registry refuses; every other
        // one must be registered before it can source a mint. Chain 1 is registered in `setUp`.
        if (chainId == 0 || chainId == block.chainid) chainId = 1;
        if (chainId != 1) token.registerChainAfterDelay(chainId, ChainTypes.EVM);
        gross = SafeCast.toUint128(bound(gross, 1, token.getMaxBridgeMintAmount()));
        token.setTreasury(spender);
        token.setBridgeFee(200);
        bytes32 transferId = keccak256("transfer");
        bytes32 transactionHash = keccak256("burn");
        uint128 fee = gross * 200 / 10_000;
        vm.prank(bridge);
        token.mintForBridge(transferId, chainId, transactionHash, logIndex, recipient, gross, gross - fee);

        FortisNetToken.BridgeMintRecord memory record = token.getBridgeMintRecords(transferId);
        assertEq(record.sourceChainId, chainId);
        assertEq(record.sourceBurnIndex, logIndex);
        assertEq(record.sourceBurnReference, transactionHash);
        assertEq(record.recipient, recipient);
        assertEq(record.grossAmount, gross);
        assertEq(record.grossAmount - record.recipientAmount, fee);
        assertEq(record.recipientAmount, gross - fee);
        assertEq(token.balanceOf(recipient) + token.balanceOf(spender), gross);
        bytes32 burnId = token.computeSourceBurnId(chainId, transactionHash, logIndex);
        assertEq(token.bridgeMintTransferIdsBySourceBurn(burnId), transferId);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.SourceBurnAlreadyMinted.selector, burnId, transferId));
        vm.prank(bridge);
        token.mintForBridge(keccak256("other"), chainId, transactionHash, logIndex, recipient, gross, 0);
        assertEq(token.totalSupply(), 1_000 * UNIT + gross);
    }

    function testBridgeGetterPreservesValuesAtPackedLimits() public {
        testFuzzBridgeGetterReturnsStoredRecord(
            type(uint64).max, type(uint32).max, SafeCast.toUint128(token.getMaxBridgeMintAmount())
        );
    }

    function testBridgeFeeAtMaximumLocalSupplyUsesExactAmounts() public {
        uint128 gross = SafeCast.toUint128(token.MAX_SUPPLY() - token.totalSupply());
        token.raiseMaxBridgeMintAmount(gross);
        token.setTreasury(spender);
        token.setBridgeFee(token.MAX_FEE_BPS());
        uint256 expectedFee = uint256(gross) * token.MAX_FEE_BPS() / token.BPS_DENOMINATOR();
        uint128 minimum = SafeCast.toUint128(gross - expectedFee);
        vm.prank(bridge);
        (uint128 net, uint128 fee) = token.mintForBridge(
            keccak256("maximum-supply-mint"), 1, keccak256("maximum-supply-burn"), 0, recipient, gross, minimum
        );
        assertEq(fee, expectedFee);
        assertEq(net, minimum);
        assertEq(uint256(net) + fee, gross);
        assertEq(token.balanceOf(recipient), net);
        assertEq(token.balanceOf(spender), fee);
        assertEq(token.totalSupply(), token.MAX_SUPPLY());
    }

    function testMaximumUint128GrossAmountStillRespectsBridgeLimit() public {
        uint256 limit = token.getMaxBridgeMintAmount();
        vm.expectRevert(
            abi.encodeWithSelector(FortisNetToken.BridgeMintAmountTooHigh.selector, type(uint128).max, limit)
        );
        vm.prank(bridge);
        token.mintForBridge(keccak256("over-limit"), 1, keccak256("burn"), 0, recipient, type(uint128).max, 0);
        assertEq(token.totalSupply(), 1_000 * UNIT);
    }

    function testFuzzBridgeAmountParameterOverflowCannotMint(uint256 value, bool minimumOverflows) public {
        value = bound(value, uint256(type(uint128).max) + 1, type(uint256).max);
        _assertBridgeAmountOverflow(value, minimumOverflows);
    }

    function testBridgeAmountParametersRejectFirstOutOfRangeValue() public {
        _assertBridgeAmountOverflow(uint256(type(uint128).max) + 1, false);
        _assertBridgeAmountOverflow(uint256(type(uint128).max) + 1, true);
    }

    function _assertBridgeAmountOverflow(uint256 value, bool minimumOverflows) internal {
        uint256 supplyBefore = token.totalSupply();
        uint256 balanceBefore = token.balanceOf(recipient);
        bytes32 transferId = keccak256(abi.encode("amount-overflow", value, minimumOverflows));
        bytes32 transactionHash = keccak256(abi.encode("amount-burn", transferId));
        // Encode a full-width value to exercise the uint128 ABI decoder without truncating it in the test.
        vm.prank(bridge);
        (bool minted,) = address(token).call(
            abi.encodeWithSelector(
                FortisNetToken.mintForBridge.selector,
                transferId,
                1,
                transactionHash,
                0,
                recipient,
                minimumOverflows ? UNIT : value,
                minimumOverflows ? value : 0
            )
        );
        assertFalse(minted);
        assertEq(token.totalSupply(), supplyBefore);
        assertEq(token.balanceOf(recipient), balanceBefore);
        assertEq(token.bridgeMintTransferIdsBySourceBurn(token.computeSourceBurnId(1, transactionHash, 0)), bytes32(0));
        // The rejected call must not consume the transfer ID or the source burn.
        vm.prank(bridge);
        token.mintForBridge(transferId, 1, transactionHash, 0, recipient, UNIT, 0);
        assertEq(token.totalSupply(), supplyBefore + UNIT);
        assertEq(token.balanceOf(recipient), balanceBefore + UNIT);
    }

    function testFuzzBridgeEvidenceOverflowLeavesAccountingUnchanged(uint256 value, bool chainIdOverflows) public {
        uint256 maximum = chainIdOverflows ? type(uint64).max : type(uint32).max;
        value = bound(value, maximum + 1, type(uint256).max);
        _assertBridgeEvidenceOverflow(value, chainIdOverflows);
    }

    function testBridgeEvidenceRejectsFirstOutOfRangeValues() public {
        _assertBridgeEvidenceOverflow(uint256(type(uint64).max) + 1, true);
        _assertBridgeEvidenceOverflow(uint256(type(uint32).max) + 1, false);
    }

    function _assertBridgeEvidenceOverflow(uint256 value, bool chainIdOverflows) internal {
        uint256 chainId = chainIdOverflows ? value : 1;
        uint256 logIndex = chainIdOverflows ? 0 : value;
        bytes32 transferId = keccak256(abi.encode(value, chainIdOverflows));
        bytes32 transactionHash = keccak256("overflow-burn");
        // Raw calldata exercises the uint64/uint32 ABI decoder without truncating the oversized value.
        vm.prank(bridge);
        (bool minted,) = address(token).call(
            abi.encodeWithSelector(
                FortisNetToken.mintForBridge.selector,
                transferId,
                chainId,
                transactionHash,
                logIndex,
                recipient,
                UNIT,
                0
            )
        );
        assertFalse(minted);

        assertEq(token.totalSupply(), 1_000 * UNIT);
        assertEq(token.balanceOf(recipient), 0);
        assertEq(
            token.bridgeMintTransferIdsBySourceBurn(keccak256(abi.encode(chainId, transactionHash, logIndex))),
            bytes32(0)
        );
        FortisNetToken.BridgeMintRecord memory record = token.getBridgeMintRecords(transferId);
        assertEq(abi.encode(record), new bytes(6 * 32));
    }

    function testFuzzUnknownBridgeRecordReturnsEmptyRecord(bytes32 transferId) public view {
        FortisNetToken.BridgeMintRecord memory record = token.getBridgeMintRecords(transferId);
        assertEq(record.sourceBurnReference, bytes32(0));
        assertEq(abi.encode(record), new bytes(6 * 32));
    }

    /// @dev The fee event casts to `uint128` without `SafeCast`, relying on `MAX_SUPPLY` keeping
    ///      both values far inside the type. This pins that reasoning at the largest value the
    ///      token can ever carry, so raising `MAX_SUPPLY` past 2**128 fails here rather than
    ///      silently truncating a log.
    function testTransferFeeEventIsExactAtMaximumLocalSupply() public {
        token.setTreasury(recipient);
        token.setTransferFee(token.MAX_FEE_BPS());
        deal(address(token), owner, token.MAX_SUPPLY(), true);

        uint256 whole = token.balanceOf(owner);
        assertEq(token.totalSupply(), token.MAX_SUPPLY());
        assertLt(whole, uint256(type(uint128).max), "the cap must keep transfers inside uint128");

        uint128 expectedFee = uint128(whole * token.MAX_FEE_BPS() / token.BPS_DENOMINATOR());
        vm.expectEmit(true, true, true, true, address(token));
        emit FortisNetToken.TransferFeeCollected(owner, spender, recipient, uint128(whole), expectedFee);
        vm.prank(owner);
        token.transfer(spender, whole);

        // The emitted values round-trip exactly: nothing was truncated by the cast.
        assertEq(token.balanceOf(recipient), expectedFee);
        assertEq(token.balanceOf(spender), whole - expectedFee);
        assertEq(uint256(uint128(whole)), whole);
    }

    function _clearBootstrapRoles() internal {
        token.revokeRole(token.RECOVERY_ROLE(), address(this));
        token.revokeRole(token.FEE_EXEMPT_ROLE(), address(this));
        token.revokeRole(token.BRIDGE_MINTER_PAUSE_ROLE(), address(this));
    }
}

contract SecurityBridgeMock {}

contract SecurityRecoveryToken is ERC20 {
    constructor() ERC20("Recovery test token", "RCT") {}

    function mint(address account, uint256 amount) external {
        _mint(account, amount);
    }
}
