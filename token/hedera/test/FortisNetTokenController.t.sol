// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Test} from "forge-std/Test.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {HederaResponseCodes as Codes} from "hiero-contracts/common/HederaResponseCodes.sol";
import {IHederaTokenService as IHts} from "hiero-contracts/token-service/IHederaTokenService.sol";
import {ChainTypes} from "xfn-evm/ChainTypes.sol";
import {FortisNetTokenController as Controller} from "../src/FortisNetTokenController.sol";
import {BridgeHarness} from "./helpers/BridgeHarness.sol";
import {HtsMock, HtsTokenMock} from "./helpers/HtsMock.sol";

contract PlainToken is ERC20("Plain", "PLN") {
    constructor() {
        _mint(msg.sender, 100);
    }
}

abstract contract ControllerFixture is Test {
    HtsMock internal constant HTS = HtsMock(address(0x167));
    uint64 internal constant CHAIN = 1;
    uint128 internal constant UNIT = 10 ** 6;
    uint256 internal constant GENESIS = 10_000_000 * UNIT;
    uint256 internal constant PAID = 100 * 10 ** 8;
    /// @dev A compressed secp256k1 public key, as the deployer gives its own.
    bytes internal constant TOKEN_ADMIN_KEY = hex"02b1bf61085c9f4e0a4d1e3c6f7a8b9c0d1e2f3a4b5c6d7e8f9a0b1c2d3e4f5a6b";

    Controller internal controller;
    HtsTokenMock internal token;
    BridgeHarness internal bridge;
    address internal deployer = makeAddr("deployer");
    address internal admin = makeAddr("admin");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal fees = makeAddr("fees");
    bytes32 internal pauseRole;
    bytes32 internal minterRole;
    bytes32 internal recoveryRole;

    function setUp() public virtual {
        vm.etch(address(HTS), type(HtsMock).runtimeCode);
        controller = _deploy(GENESIS);
        token = HtsTokenMock(controller.token());
        pauseRole = controller.BRIDGE_MINTER_PAUSE_ROLE();
        minterRole = controller.BRIDGE_MINTER_ROLE();
        recoveryRole = controller.RECOVERY_ROLE();
        address[4] memory holders = [admin, alice, bob, fees];
        for (uint256 i; i < holders.length; ++i) {
            vm.prank(holders[i]);
            token.associate();
        }
        bridge = new BridgeHarness(controller);
        bridge.associate();
    }

    function _deploy(uint256 supply) internal returns (Controller) {
        vm.deal(deployer, PAID);
        vm.prank(deployer);
        return new Controller{value: PAID}(admin, supply, TOKEN_ADMIN_KEY);
    }

    function _openBridge() internal {
        vm.startPrank(admin);
        controller.proposeBridgeMinter(address(bridge));
        controller.proposeChain(CHAIN, ChainTypes.EVM);
        vm.stopPrank();
        vm.warp(block.timestamp + controller.CONFIG_DELAY());
        controller.activateBridgeMinter();
        controller.activateChain(CHAIN);
    }

    /// @dev Names the treasury and sets the bridge fee: a raise by proposal and two days, the rest at once.
    function _setBridgeFee(uint256 bridgeFee) internal {
        vm.startPrank(admin);
        if (controller.getTreasury() != fees) controller.setTreasury(fees);
        if (bridgeFee > controller.getBridgeFee()) {
            controller.proposeBridgeFee(bridgeFee);
            vm.stopPrank();
            vm.warp(block.timestamp + controller.CONFIG_DELAY());
            controller.activateBridgeFee();
        } else {
            controller.setBridgeFee(bridgeFee);
            vm.stopPrank();
        }
    }

    function _mint(uint256 id, address to, uint128 gross) internal {
        bridge.mint(bytes32(id), CHAIN, keccak256(abi.encode("burn", id)), to, gross, 0);
    }

    function _htsFailure(bytes4 selector, int32 code) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(Controller.HtsCallFailed.selector, selector, int64(code));
    }

    function _missingRole(address account, bytes32 role) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, account, role);
    }
}

contract FortisNetTokenControllerTest is ControllerFixture {
    // ---------------------------------------------------------------- creation and genesis

    function testTokenDefinition() public view {
        IHts.HederaToken memory d = HTS.definition(address(token));
        assertEq(d.name, "FortisNet Token");
        assertEq(d.symbol, "XFN");
        // Where HIP-405 has wallets look for the description and logos.
        assertEq(d.memo, "https://token.fortisnet.io/hedera");
        assertEq(token.decimals(), 6);
        assertTrue(d.tokenSupplyType);
        assertEq(uint64(d.maxSupply), controller.MAX_SUPPLY());
        assertEq(d.treasury, address(controller));
        assertFalse(d.freezeDefault);
        assertEq(HTS.lastInitialSupply(), 0);
        assertEq(d.expiry.autoRenewAccount, address(controller));
        assertEq(d.expiry.autoRenewPeriod, 90 days);
    }

    /// @dev The supply key (bit 4), a plain contractId key, and the admin key (bit 0), the deployer's own.
    ///      Without a fee-schedule key (bit 5) the token can never be given a transfer fee, and the other
    ///      keys can never be added either.
    function testTokenKeys() public view {
        IHts.TokenKey[] memory keys = HTS.definition(address(token)).tokenKeys;
        assertEq(keys.length, 2);
        assertEq(keys[0].keyType, 16);
        assertEq(keys[0].key.contractId, address(controller));
        assertEq(keys[0].key.delegatableContractId, address(0));
        assertFalse(keys[0].key.inheritAccountKey);
        assertEq(keys[0].key.ed25519.length + keys[0].key.ECDSA_secp256k1.length, 0);
        assertEq(keys[1].keyType, 1);
        assertEq(keys[1].key.ECDSA_secp256k1, TOKEN_ADMIN_KEY);
        assertEq(keys[1].key.contractId, address(0));
        assertEq(keys[1].key.delegatableContractId, address(0));
        assertFalse(keys[1].key.inheritAccountKey);
        assertEq(keys[1].key.ed25519.length, 0);
    }

    /// @dev Without an admin key the token is immutable from the start: the supply key is its only key.
    function testTokenWithoutAnAdminKey() public {
        vm.deal(deployer, PAID);
        vm.prank(deployer);
        Controller plain = new Controller{value: PAID}(admin, GENESIS, "");
        IHts.TokenKey[] memory keys = HTS.definition(plain.token()).tokenKeys;
        assertEq(keys.length, 1);
        assertEq(keys[0].keyType, 16);
        assertEq(keys[0].key.contractId, address(plain));
    }

    /// @dev Only a compressed secp256k1 public key: 33 bytes that start with 0x02 or 0x03.
    function testTokenAdminKeyMustBeACompressedPublicKey() public {
        bytes memory uncompressed = abi.encodePacked(hex"04", bytes32(uint256(1)), bytes32(uint256(2)));
        bytes memory wrongPrefix = abi.encodePacked(hex"05", bytes32(uint256(1)));
        bytes[4] memory bad = [abi.encodePacked(bytes32(uint256(1))), uncompressed, wrongPrefix, bytes(hex"02")];
        vm.deal(deployer, PAID);
        vm.startPrank(deployer);
        for (uint256 i; i < bad.length; ++i) {
            vm.expectRevert(Controller.InvalidTokenAdminKey.selector);
            new Controller{value: PAID}(admin, 0, bad[i]);
        }
        new Controller{value: PAID}(admin, 0, abi.encodePacked(hex"03", bytes32(uint256(1))));
        vm.stopPrank();
    }

    function testConstructorRefundsUnusedHbar() public view {
        assertEq(address(controller).balance, 0);
        assertEq(deployer.balance, PAID - HTS.CREATION_FEE());
    }

    function testConstructorRejectsBadInput() public {
        uint256 cap = controller.MAX_SUPPLY();
        vm.expectRevert(abi.encodeWithSelector(Controller.CapExceeded.selector, cap + 1, cap));
        new Controller(admin, cap + 1, TOKEN_ADMIN_KEY);
        vm.expectRevert(_htsFailure(IHts.createFungibleToken.selector, Codes.INSUFFICIENT_TX_FEE));
        new Controller(admin, 0, TOKEN_ADMIN_KEY);
        vm.expectRevert();
        new Controller(address(0), 0, TOKEN_ADMIN_KEY);
    }

    function testGenesisOnceToTheOriginalAdministrator() public {
        assertEq(token.totalSupply(), 0);
        vm.prank(admin);
        controller.beginDefaultAdminTransfer(bob);
        vm.warp(block.timestamp + 2 days + 1);
        vm.prank(bob);
        controller.acceptDefaultAdminTransfer();

        controller.mintGenesis();
        assertEq(token.balanceOf(admin), GENESIS);
        assertEq(controller.pendingGenesisSupply(), 0);
        vm.expectRevert(Controller.GenesisAlreadyMinted.selector);
        controller.mintGenesis();
    }

    function testGenesisRetriesAfterAssociation() public {
        vm.prank(admin);
        token.dissociate();
        vm.expectRevert(_htsFailure(IHts.transferToken.selector, Codes.TOKEN_NOT_ASSOCIATED_TO_ACCOUNT));
        controller.mintGenesis();
        assertEq(token.totalSupply(), 0);
        vm.prank(admin);
        token.associate();
        controller.mintGenesis();
        assertEq(token.balanceOf(admin), GENESIS);
    }

    function testZeroGenesis() public {
        Controller other = _deploy(0);
        vm.expectRevert(Controller.GenesisAlreadyMinted.selector);
        other.mintGenesis();
    }

    // ---------------------------------------------------------------- HTS failures

    /// @dev Every way a system call can fail must revert, for every call the controller makes.
    function testEveryHtsFailureReverts() public {
        _openBridge();
        controller.mintGenesis();
        vm.prank(admin);
        token.approve(address(controller), 1);

        bytes4[4] memory selectors =
            [IHts.mintToken.selector, IHts.transferToken.selector, IHts.transferFrom.selector, IHts.burnToken.selector];
        for (uint256 i; i < selectors.length; ++i) {
            for (uint256 f = 1; f <= uint256(type(HtsMock.Fault).max); ++f) {
                HtsMock.Fault fault = HtsMock.Fault(f);
                HTS.setFault(selectors[i], fault);
                vm.expectRevert(
                    _htsFailure(
                        selectors[i], fault == HtsMock.Fault.ReturnCode ? Codes.INVALID_SIGNATURE : Codes.UNKNOWN
                    )
                );
                if (i < 2) {
                    _mint(1, bob, 1);
                } else {
                    vm.prank(admin);
                    controller.burn(1);
                }
            }
        }
        HTS.setFault(bytes4(0), HtsMock.Fault.None);
        assertEq(token.totalSupply(), GENESIS);
        assertEq(controller.getBridgeMintRecords(bytes32(uint256(1))).grossAmount, 0);
        _mint(1, bob, 1);
    }

    // ---------------------------------------------------------------- bridge mint and burn

    function testBridgeMintRecordsAndDelivers() public {
        _openBridge();
        _setBridgeFee(200);
        _mint(1, bob, 100 * UNIT);
        assertEq(token.balanceOf(bob), 98 * UNIT);
        assertEq(token.balanceOf(fees), 2 * UNIT);
        assertEq(token.balanceOf(address(controller)), 0);
        Controller.BridgeMintRecord memory r = controller.getBridgeMintRecords(bytes32(uint256(1)));
        assertEq(r.recipient, bob);
        assertEq(r.sourceChainId, CHAIN);
        assertEq(r.grossAmount, 100 * UNIT);
        assertEq(r.recipientAmount, 98 * UNIT);
    }

    function testBridgeMintToTreasuryPaysNoFee() public {
        _openBridge();
        _setBridgeFee(200);
        _mint(1, fees, 100 * UNIT);
        assertEq(token.balanceOf(fees), 100 * UNIT);
    }

    function testBridgeMintRejectsReplaysAndBadEvidence() public {
        _openBridge();
        bytes32 id = bytes32(uint256(1));
        bytes32 burnRef = keccak256("burn");
        bridge.mint(id, CHAIN, burnRef, bob, 5, 5);

        vm.expectRevert(abi.encodeWithSelector(Controller.BridgeTransferAlreadyMinted.selector, id));
        bridge.mint(id, CHAIN, keccak256("other"), bob, 5, 5);
        bytes32 burnId = controller.computeSourceBurnId(CHAIN, burnRef, 0);
        vm.expectRevert(abi.encodeWithSelector(Controller.SourceBurnAlreadyMinted.selector, burnId, id));
        bridge.mint(bytes32(uint256(2)), CHAIN, burnRef, bob, 5, 5);

        id = bytes32(uint256(3));
        burnRef = keccak256("burn 3");
        vm.expectRevert(Controller.InvalidBridgeMintEvidence.selector);
        bridge.mint(0, CHAIN, burnRef, bob, 5, 5);
        vm.expectRevert(Controller.InvalidBridgeMintEvidence.selector);
        bridge.mint(id, CHAIN, 0, bob, 5, 5);
        vm.expectRevert(abi.encodeWithSelector(Controller.ChainNotRegistered.selector, 2));
        bridge.mint(id, 2, burnRef, bob, 5, 5);
        vm.expectRevert(Controller.InvalidAmount.selector);
        bridge.mint(id, CHAIN, burnRef, bob, 0, 0);
        vm.expectRevert(abi.encodeWithSelector(Controller.MinimumRecipientAmountNotMet.selector, 5, 6));
        bridge.mint(id, CHAIN, burnRef, bob, 5, 6);
        address[3] memory bad = [address(0), address(controller), address(token)];
        for (uint256 i; i < bad.length; ++i) {
            vm.expectRevert(Controller.InvalidAddress.selector);
            bridge.mint(id, CHAIN, burnRef, bad[i], 5, 5);
        }
        assertEq(token.totalSupply(), 5);
    }

    function testBridgeMintLimitAndNetworkCap() public {
        controller = _deploy(controller.MAX_SUPPLY() - 1);
        token = HtsTokenMock(controller.token());
        vm.prank(admin);
        token.associate();
        vm.prank(bob);
        token.associate();
        bridge = new BridgeHarness(controller);
        _openBridge();
        controller.mintGenesis();

        uint128 limit = uint128(controller.DEFAULT_MAX_BRIDGE_MINT_AMOUNT());
        vm.expectRevert(abi.encodeWithSelector(Controller.BridgeMintAmountTooHigh.selector, limit + 1, limit));
        _mint(1, bob, limit + 1);
        vm.expectRevert(_htsFailure(IHts.mintToken.selector, Codes.TOKEN_MAX_SUPPLY_REACHED));
        _mint(1, bob, 2);
        _mint(1, bob, 1);
        assertEq(token.totalSupply(), controller.MAX_SUPPLY());
    }

    function testPauseStopsMintsButNotBurns() public {
        _openBridge();
        _mint(1, address(bridge), 10);
        vm.prank(admin);
        controller.pauseBridge();
        vm.expectRevert(Controller.BridgeMintingPaused.selector);
        _mint(2, bob, 10);
        bridge.approve(10);
        bridge.burn(bytes32(uint256(9)), CHAIN, 10);
        assertEq(token.totalSupply(), 0);

        vm.startPrank(admin);
        controller.grantRole(pauseRole, bob);
        vm.stopPrank();
        vm.expectRevert(_missingRole(bob, bytes32(0)));
        vm.prank(bob);
        controller.unpauseBridge();
        vm.prank(admin);
        controller.unpauseBridge();
        assertFalse(controller.isBridgePaused());
        _mint(2, bob, 10);
    }

    function testBridgeBurnChecks() public {
        _openBridge();
        _mint(1, address(bridge), 10);
        vm.expectRevert(_htsFailure(IHts.transferFrom.selector, Codes.SPENDER_DOES_NOT_HAVE_ALLOWANCE));
        bridge.burn(bytes32(uint256(9)), CHAIN, 10);
        bridge.approve(10);
        vm.expectRevert(Controller.InvalidBridgeBurnEvidence.selector);
        bridge.burn(0, CHAIN, 10);
        vm.expectRevert(Controller.InvalidAmount.selector);
        bridge.burn(bytes32(uint256(9)), CHAIN, 0);
        vm.expectRevert(abi.encodeWithSelector(Controller.ChainNotRegistered.selector, 2));
        bridge.burn(bytes32(uint256(9)), 2, 10);
        vm.expectEmit(address(controller));
        emit Controller.BridgeBurn(bytes32(uint256(9)), address(bridge), CHAIN, 10);
        bridge.burn(bytes32(uint256(9)), CHAIN, 10);
        assertEq(token.totalSupply(), 0);
    }

    function testHolderBurnIsExact() public {
        controller.mintGenesis();
        vm.startPrank(admin);
        token.transfer(alice, 100 * UNIT);
        vm.stopPrank();
        vm.startPrank(alice);
        token.approve(address(controller), 50 * UNIT);
        vm.expectEmit(address(controller));
        emit Controller.HolderBurn(alice, 50 * UNIT);
        controller.burn(50 * UNIT);
        assertEq(token.balanceOf(alice), 50 * UNIT);
        assertEq(token.totalSupply(), GENESIS - 50 * UNIT);
        vm.expectRevert(Controller.InvalidAmount.selector);
        controller.burn(0);
        // Must not wrap around in the int64 conversion.
        vm.expectRevert(Controller.InvalidAmount.selector);
        controller.burn(2 ** 64 + 1);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- fees

    function testTreasuryRules() public {
        vm.startPrank(admin);
        vm.expectRevert(Controller.InvalidAddress.selector);
        controller.setTreasury(address(controller));
        vm.expectRevert(Controller.InvalidAddress.selector);
        controller.setTreasury(address(token));
        vm.expectEmit(address(controller));
        emit Controller.TreasuryUpdated(address(0), fees);
        controller.setTreasury(fees);
        assertEq(controller.getTreasury(), fees);
        controller.setTreasury(address(0));
        vm.stopPrank();
        _setBridgeFee(100);
        vm.startPrank(admin);
        vm.expectRevert(Controller.TreasuryRequiredForNonZeroFees.selector);
        controller.setTreasury(address(0));
        controller.setTreasury(bob);
        assertEq(controller.getTreasury(), bob);
        vm.stopPrank();
    }

    /// @dev A raise is announced two days ahead, so that a transfer on its way can finish at the old fee.
    function testBridgeFeeLowersNowAndRaisesLater() public {
        vm.startPrank(admin);
        vm.expectRevert(abi.encodeWithSelector(Controller.BridgeFeeIncreaseRequiresProposal.selector, 1, 0));
        controller.setBridgeFee(1);
        vm.expectRevert(Controller.TreasuryRequiredForNonZeroFees.selector);
        controller.proposeBridgeFee(100);
        controller.setTreasury(fees);
        vm.expectRevert(abi.encodeWithSelector(Controller.FeeTooHigh.selector, 201, 200));
        controller.proposeBridgeFee(201);
        vm.expectRevert(abi.encodeWithSelector(Controller.InvalidBridgeFee.selector, 0));
        controller.proposeBridgeFee(0);

        uint48 readyAt = uint48(block.timestamp) + controller.CONFIG_DELAY();
        vm.expectEmit(address(controller));
        emit Controller.BridgeFeeProposed(100, readyAt);
        controller.proposeBridgeFee(100);
        (uint256 pending, uint48 ready, uint48 expires) = controller.getPendingBridgeFee();
        assertEq(pending, 100);
        assertEq(ready, readyAt);
        assertEq(expires, readyAt + controller.PROPOSAL_WINDOW());
        vm.stopPrank();

        vm.expectRevert(abi.encodeWithSelector(Controller.ProposalNotReady.selector, readyAt));
        controller.activateBridgeFee();
        assertEq(controller.getBridgeFee(), 0);
        vm.warp(readyAt);
        // The treasury was removed since: there is nobody to pay a fee to.
        vm.prank(admin);
        controller.setTreasury(address(0));
        vm.expectRevert(Controller.TreasuryRequiredForNonZeroFees.selector);
        controller.activateBridgeFee();
        vm.prank(admin);
        controller.setTreasury(fees);
        vm.expectEmit(address(controller));
        emit Controller.BridgeFeeUpdated(0, 100);
        vm.prank(alice);
        controller.activateBridgeFee();
        assertEq(controller.getBridgeFee(), 100);
        (pending, ready, expires) = controller.getPendingBridgeFee();
        assertEq(pending + ready + expires, 0);
        vm.expectRevert(Controller.NoPendingBridgeFee.selector);
        controller.activateBridgeFee();

        vm.startPrank(admin);
        vm.expectRevert(abi.encodeWithSelector(Controller.InvalidBridgeFee.selector, 100));
        controller.proposeBridgeFee(100);
        // A second proposal replaces the first, and lowering the fee withdraws what is waiting.
        controller.proposeBridgeFee(150);
        vm.expectEmit(address(controller));
        emit Controller.BridgeFeeProposalCancelled(150);
        controller.proposeBridgeFee(200);
        vm.expectEmit(address(controller));
        emit Controller.BridgeFeeProposalCancelled(200);
        vm.expectEmit(address(controller));
        emit Controller.BridgeFeeUpdated(100, 50);
        controller.setBridgeFee(50);
        assertEq(controller.getBridgeFee(), 50);
        vm.expectRevert(Controller.NoPendingBridgeFee.selector);
        controller.activateBridgeFee();
        vm.expectRevert(Controller.NoPendingBridgeFee.selector);
        controller.cancelBridgeFeeProposal();

        controller.proposeBridgeFee(200);
        vm.stopPrank();
        vm.warp(block.timestamp + controller.CONFIG_DELAY() + controller.PROPOSAL_WINDOW() + 1);
        vm.expectRevert();
        controller.activateBridgeFee();
        assertEq(controller.getBridgeFee(), 50);
    }

    /// @dev XFN on Hedera has no transfer fee and no key that could add one: what is sent arrives.
    function testFuzzTransfersArriveInFull(uint256 value) public {
        controller.mintGenesis();
        value = bound(value, 0, GENESIS);
        _setBridgeFee(200);
        vm.prank(admin);
        token.transfer(bob, value);
        assertEq(token.balanceOf(bob), value);
        assertEq(token.balanceOf(fees), 0);
    }

    function testFuzzBridgeFeeSplitIsLossless(uint128 gross, uint16 bps) public {
        _openBridge();
        gross = uint128(bound(gross, 1, controller.DEFAULT_MAX_BRIDGE_MINT_AMOUNT()));
        _setBridgeFee(bound(bps, 0, 200));
        _mint(1, bob, gross);
        assertEq(token.balanceOf(bob) + token.balanceOf(fees), gross);
        assertEq(token.balanceOf(fees), uint256(gross) * controller.getBridgeFee() / 10_000);
        assertEq(token.totalSupply(), gross);
    }

    function testCheckDelivery() public {
        assertEq(controller.checkDelivery(bob, 5), Codes.SUCCESS);
        assertEq(controller.checkDelivery(makeAddr("stranger"), 5), Codes.TOKEN_NOT_ASSOCIATED_TO_ACCOUNT);
        assertEq(token.totalSupply(), 0);
        assertEq(token.balanceOf(bob), 0);
        controller.mintGenesis();
        assertEq(controller.checkDelivery(bob, controller.MAX_SUPPLY()), Codes.TOKEN_MAX_SUPPLY_REACHED);
        HTS.setFault(IHts.mintToken.selector, HtsMock.Fault.RevertEmpty);
        assertEq(controller.checkDelivery(bob, 5), Codes.UNKNOWN);
        vm.expectRevert(Controller.InvalidAddress.selector);
        controller.checkDelivery(address(controller), 5);
        vm.expectRevert(Controller.InvalidAmount.selector);
        controller.checkDelivery(bob, 0);
        vm.expectRevert(Controller.InvalidAddress.selector);
        controller.simulateDelivery(bob, 5);
    }

    // ---------------------------------------------------------------- governance

    function testEveryAdministratorFunctionIsGated() public {
        bytes[] memory calls = new bytes[](9);
        calls[0] = abi.encodeCall(controller.proposeBridgeMinter, (bob));
        calls[1] = abi.encodeCall(controller.clearBridgeMinter, ());
        calls[2] = abi.encodeCall(controller.setMaxBridgeMintAmount, (1));
        calls[3] = abi.encodeCall(controller.proposeMaxBridgeMintAmount, (1));
        calls[4] = abi.encodeCall(controller.proposeChain, (5, 1));
        calls[5] = abi.encodeCall(controller.unpauseBridge, ());
        calls[6] = abi.encodeCall(controller.setTreasury, (bob));
        calls[7] = abi.encodeCall(controller.proposeBridgeFee, (1));
        calls[8] = abi.encodeCall(controller.setBridgeFee, (0));
        for (uint256 i; i < calls.length; ++i) {
            vm.prank(alice);
            (bool ok, bytes memory reason) = address(controller).call(calls[i]);
            assertFalse(ok);
            assertEq(reason, _missingRole(alice, bytes32(0)));
        }
        vm.startPrank(alice);
        vm.expectRevert(_missingRole(alice, minterRole));
        controller.mintForBridge(bytes32(uint256(1)), CHAIN, bytes32(uint256(1)), 0, alice, 1, 0);
        vm.expectRevert(_missingRole(alice, minterRole));
        controller.burnForBridge(bytes32(uint256(1)), CHAIN, 1);
        vm.expectRevert(_missingRole(alice, pauseRole));
        controller.pauseBridge();
        vm.expectRevert(_missingRole(alice, pauseRole));
        controller.cancelBridgeMinterProposal();
        vm.expectRevert(_missingRole(alice, pauseRole));
        controller.cancelBridgeFeeProposal();
        vm.expectRevert(_missingRole(alice, recoveryRole));
        controller.recoverERC20(IERC20(address(token)), alice, 1);
        vm.expectRevert(_missingRole(alice, recoveryRole));
        controller.recoverHbar(payable(alice));
        vm.stopPrank();
    }

    function testBridgeMinterDelayWindowAndExpiry() public {
        vm.expectRevert(Controller.NoPendingBridgeMinter.selector);
        controller.activateBridgeMinter();
        vm.prank(admin);
        controller.proposeBridgeMinter(address(bridge));
        (, uint48 readyAt, uint48 expiresAt) = controller.getPendingBridgeMinter();
        vm.warp(readyAt - 1);
        vm.expectRevert(abi.encodeWithSelector(Controller.ProposalNotReady.selector, readyAt));
        controller.activateBridgeMinter();
        vm.warp(uint256(expiresAt) + 1);
        vm.expectRevert(abi.encodeWithSelector(Controller.ProposalExpired.selector, expiresAt));
        controller.activateBridgeMinter();
        vm.prank(admin);
        controller.proposeBridgeMinter(address(bridge));
        vm.warp(block.timestamp + 9 days);
        controller.activateBridgeMinter();
        assertTrue(controller.hasRole(minterRole, address(bridge)));
        vm.prank(admin);
        controller.clearBridgeMinter();
        assertFalse(controller.hasRole(minterRole, address(bridge)));
        assertEq(controller.getBridgeMinter(), address(0));
    }

    function testBridgeMinterCandidateChecks() public {
        vm.startPrank(admin);
        address[3] memory bad = [address(0), address(controller), address(token)];
        for (uint256 i; i < bad.length; ++i) {
            vm.expectRevert(Controller.InvalidAddress.selector);
            controller.proposeBridgeMinter(bad[i]);
        }
        vm.expectRevert(abi.encodeWithSelector(Controller.AdminCannotBeBridgeMinter.selector, admin));
        controller.proposeBridgeMinter(admin);
        vm.expectRevert(Controller.BridgeMinterRoleManagedBySetter.selector);
        controller.grantRole(minterRole, bob);
        controller.proposeBridgeMinter(bob);
        vm.stopPrank();

        vm.warp(block.timestamp + 2 days);
        vm.expectRevert(abi.encodeWithSelector(Controller.BridgeMinterMustBeContract.selector, bob));
        controller.activateBridgeMinter();
        vm.etch(bob, abi.encodePacked(hex"ef0100", address(bridge)));
        vm.expectRevert(abi.encodeWithSelector(Controller.BridgeMinterMustNotBeDelegatedEOA.selector, bob));
        controller.activateBridgeMinter();
    }

    function testMinterAndAdministratorStaySeparate() public {
        _openBridge();
        vm.startPrank(admin);
        vm.expectRevert(abi.encodeWithSelector(Controller.AdminCannotBeBridgeMinter.selector, address(bridge)));
        controller.beginDefaultAdminTransfer(address(bridge));
        vm.expectRevert(Controller.BridgeMinterRoleManagedBySetter.selector);
        controller.revokeRole(minterRole, address(bridge));
        BridgeHarness next = new BridgeHarness(controller);
        controller.beginDefaultAdminTransfer(address(next));
        vm.expectRevert(abi.encodeWithSelector(Controller.AdminCannotBeBridgeMinter.selector, address(next)));
        controller.proposeBridgeMinter(address(next));
        vm.stopPrank();
        vm.prank(address(bridge));
        vm.expectRevert(Controller.BridgeMinterRoleManagedBySetter.selector);
        controller.renounceRole(minterRole, address(bridge));
    }

    function testHandoverStripsRolesAndVoidsProposals() public {
        vm.startPrank(admin);
        controller.proposeBridgeMinter(address(bridge));
        controller.proposeChain(CHAIN, ChainTypes.EVM);
        controller.proposeMaxBridgeMintAmount(controller.MAX_SUPPLY());
        controller.setTreasury(fees);
        controller.proposeBridgeFee(100);
        controller.beginDefaultAdminTransfer(bob);
        vm.stopPrank();
        vm.warp(block.timestamp + 2 days + 1);
        vm.prank(bob);
        controller.acceptDefaultAdminTransfer();
        assertFalse(controller.hasRole(pauseRole, admin));
        assertFalse(controller.hasRole(recoveryRole, admin));
        vm.expectRevert(Controller.NoPendingBridgeFee.selector);
        controller.activateBridgeFee();
        vm.expectRevert(Controller.NoPendingBridgeMinter.selector);
        controller.activateBridgeMinter();
        vm.expectRevert(abi.encodeWithSelector(Controller.NoPendingChain.selector, CHAIN));
        controller.activateChain(CHAIN);
        vm.expectRevert(Controller.NoPendingMaxBridgeMintAmount.selector);
        controller.activateMaxBridgeMintAmount();
    }

    function testAdministratorRenounceVoidsProposals() public {
        vm.prank(admin);
        controller.proposeBridgeMinter(address(bridge));
        // Renouncing a role one does not hold must void nothing.
        vm.prank(alice);
        controller.renounceRole(bytes32(0), alice);
        (address candidate,,) = controller.getPendingBridgeMinter();
        assertEq(candidate, address(bridge));
        vm.prank(admin);
        controller.beginDefaultAdminTransfer(address(0));
        vm.warp(block.timestamp + 2 days + 1);
        vm.prank(admin);
        controller.renounceRole(bytes32(0), admin);
        vm.expectRevert(Controller.NoPendingBridgeMinter.selector);
        controller.activateBridgeMinter();
    }

    function testPauserCanCancelEveryProposal() public {
        vm.startPrank(admin);
        controller.grantRole(pauseRole, alice);
        controller.proposeBridgeMinter(address(bridge));
        controller.proposeChain(CHAIN, ChainTypes.EVM);
        controller.proposeMaxBridgeMintAmount(controller.MAX_SUPPLY());
        controller.setTreasury(fees);
        controller.proposeBridgeFee(100);
        vm.stopPrank();
        vm.startPrank(alice);
        vm.expectEmit(address(controller));
        emit Controller.BridgeFeeProposalCancelled(100);
        controller.cancelBridgeFeeProposal();
        controller.cancelBridgeMinterProposal();
        controller.cancelChainProposal(CHAIN);
        controller.cancelMaxBridgeMintAmountProposal();
        vm.stopPrank();
        (address candidate,,) = controller.getPendingBridgeMinter();
        assertEq(candidate, address(0));
        (, uint48 readyAt,) = controller.getPendingChain(CHAIN);
        assertEq(readyAt, 0);
        (uint256 limit,,) = controller.getPendingMaxBridgeMintAmount();
        assertEq(limit, 0);
    }

    function testMintLimitLowersNowAndRaisesLater() public {
        uint256 cap = controller.MAX_SUPPLY();
        vm.startPrank(admin);
        vm.expectRevert(abi.encodeWithSelector(Controller.InvalidBridgeMintLimit.selector, 0));
        controller.setMaxBridgeMintAmount(0);
        controller.setMaxBridgeMintAmount(10);
        vm.expectRevert(abi.encodeWithSelector(Controller.BridgeMintLimitIncreaseRequiresProposal.selector, 11, 10));
        controller.setMaxBridgeMintAmount(11);
        vm.expectRevert(abi.encodeWithSelector(Controller.InvalidBridgeMintLimit.selector, cap + 1));
        controller.proposeMaxBridgeMintAmount(cap + 1);
        controller.proposeMaxBridgeMintAmount(cap);
        vm.stopPrank();
        vm.warp(block.timestamp + 2 days);
        controller.activateMaxBridgeMintAmount();
        assertEq(controller.getMaxBridgeMintAmount(), cap);
    }

    function testChainRegistryRules() public {
        vm.startPrank(admin);
        vm.expectRevert(abi.encodeWithSelector(Controller.InvalidChainId.selector, 0));
        controller.proposeChain(0, 1);
        vm.expectRevert(abi.encodeWithSelector(Controller.InvalidChainId.selector, block.chainid));
        controller.proposeChain(uint64(block.chainid), 1);
        vm.expectRevert(abi.encodeWithSelector(Controller.InvalidChainType.selector, 4));
        controller.proposeChain(CHAIN, 4);
        controller.proposeChain(CHAIN, ChainTypes.RAW32);
        vm.expectRevert(abi.encodeWithSelector(Controller.ChainAlreadyProposed.selector, CHAIN));
        controller.proposeChain(CHAIN, ChainTypes.EVM);
        vm.warp(block.timestamp + 2 days);
        controller.activateChain(CHAIN);
        assertEq(controller.getChainType(CHAIN), ChainTypes.RAW32);
        vm.expectRevert(abi.encodeWithSelector(Controller.ChainAlreadyRegistered.selector, CHAIN));
        controller.proposeChain(CHAIN, ChainTypes.EVM);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- recovery

    function testRecovery() public {
        controller.mintGenesis();
        PlainToken plain = new PlainToken();
        plain.transfer(address(controller), 100);
        vm.deal(address(controller), 7);
        vm.startPrank(admin);
        token.transfer(address(controller), 5);
        controller.recoverERC20(plain, bob, 100);
        controller.recoverERC20(IERC20(address(token)), bob, 5);
        controller.recoverHbar(payable(bob));
        vm.expectRevert(Controller.InvalidAmount.selector);
        controller.recoverHbar(payable(bob));
        vm.expectRevert(Controller.InvalidAddress.selector);
        controller.recoverERC20(plain, address(controller), 1);
        vm.stopPrank();
        assertEq(plain.balanceOf(bob), 100);
        assertEq(token.balanceOf(bob), 5);
        assertEq(bob.balance, 7);
    }
}

/// @dev Random bridge mints, burns, transfers and fee changes by valid callers.
contract ControllerHandler is ControllerFixture {
    uint256 public minted;
    uint256 public burned;
    uint256 private _nextId = 1;

    constructor() {
        setUp();
        _openBridge();
        controller.mintGenesis();
        minted = GENESIS;
        _setBridgeFee(0);
        address[3] memory holders = [admin, alice, bob];
        for (uint256 i; i < holders.length; ++i) {
            vm.prank(holders[i]);
            token.approve(address(controller), type(uint256).max);
        }
        bridge.approve(type(uint256).max);
    }

    function mint(uint256 to, uint128 gross) external {
        gross = uint128(bound(gross, 1, 1_000_000 * UNIT));
        _mint(_nextId++, _holder(to), gross);
        minted += gross;
    }

    function burn(uint256 from, uint256 amount) external {
        address holder = _holder(from);
        amount = bound(amount, 0, token.balanceOf(holder));
        if (amount == 0) return;
        if (holder == address(bridge)) {
            bridge.burn(bytes32(_nextId++), CHAIN, uint128(amount));
        } else {
            vm.prank(holder);
            controller.burn(amount);
        }
        burned += amount;
    }

    function transfer(uint256 from, uint256 to, uint256 amount) external {
        address holder = _holder(from);
        amount = bound(amount, 0, token.balanceOf(holder));
        vm.prank(holder);
        token.transfer(_holder(to), amount);
    }

    function changeFees(uint256 bridgeFee) external {
        _setBridgeFee(bound(bridgeFee, 0, 200));
    }

    function _holder(uint256 seed) private view returns (address) {
        return [admin, alice, bob, address(bridge)][seed % 4];
    }

    function check() external view {
        assertEq(token.totalSupply(), minted - burned, "supply");
        assertEq(token.balanceOf(address(controller)), 0, "controller holds nothing");
    }
}

contract ControllerInvariantTest is Test {
    ControllerHandler private _handler;

    function setUp() public {
        _handler = new ControllerHandler();
        bytes4[] memory selectors = new bytes4[](4);
        selectors[0] = ControllerHandler.mint.selector;
        selectors[1] = ControllerHandler.burn.selector;
        selectors[2] = ControllerHandler.transfer.selector;
        selectors[3] = ControllerHandler.changeFees.selector;
        targetSelector(FuzzSelector({addr: address(_handler), selectors: selectors}));
        targetContract(address(_handler));
    }

    function invariantSupplyIsMintsMinusBurns() public view {
        _handler.check();
    }
}
