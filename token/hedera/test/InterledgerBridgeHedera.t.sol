// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {HederaResponseCodes as Codes} from "hiero-contracts/common/HederaResponseCodes.sol";
import {IHederaTokenService as IHts} from "hiero-contracts/token-service/IHederaTokenService.sol";
import {ChainTypes} from "xfn-evm/ChainTypes.sol";
import {FortisNetToken} from "xfn-evm/FortisNetToken.sol";
import {InterledgerBridge} from "xfn-evm/InterledgerBridge.sol";
import {FortisNetTokenController as Controller} from "../src/FortisNetTokenController.sol";
import {InterledgerBridgeHedera as Bridge} from "../src/InterledgerBridgeHedera.sol";
import {ControllerFixture} from "./FortisNetTokenController.t.sol";

/// @dev Pairs the Hedera bridge with the unmodified EVM bridge and token, and switches `block.chainid`
///      between them. The two bridges share one ABI, so both are addressed through the Hedera type.
abstract contract PairFixture is ControllerFixture {
    uint64 internal constant HEDERA = 295;
    uint64 internal constant ETHEREUM = 1;
    bytes32 internal constant SECRET = bytes32(uint256(0x123456));

    Bridge internal hedera;
    Bridge internal ethereum;
    FortisNetToken internal ethToken;

    function setUp() public virtual override {
        vm.chainId(HEDERA);
        super.setUp();
        controller.mintGenesis();
        vm.prank(admin);
        token.transfer(alice, 1_000 * UNIT);
        hedera = new Bridge(admin, address(controller), ETHEREUM, _config(), bytes32(0), bytes32(0));

        vm.chainId(ETHEREUM);
        ethToken = new FortisNetToken(admin, GENESIS);
        ethereum = Bridge(
            address(new InterledgerBridge(admin, address(ethToken), HEDERA, _evmConfig(), bytes32(0), bytes32(0)))
        );
        vm.startPrank(admin);
        ethToken.transfer(alice, 1_000 * UNIT);
        ethToken.proposeChain(HEDERA, ChainTypes.EVM);
        ethToken.proposeBridgeMinter(address(ethereum));
        vm.chainId(HEDERA);
        controller.proposeChain(ETHEREUM, ChainTypes.EVM);
        controller.proposeBridgeMinter(address(hedera));
        vm.warp(block.timestamp + 2 days);
        controller.activateChain(ETHEREUM);
        controller.activateBridgeMinter();
        // The counterpart token is the HTS token, not the controller.
        hedera.setCounterpart(_party(address(ethereum)), _party(address(ethToken)));
        vm.chainId(ETHEREUM);
        ethToken.activateChain(HEDERA);
        ethToken.activateBridgeMinter();
        ethereum.setCounterpart(_party(address(hedera)), _party(address(token)));
        vm.stopPrank();
    }

    function _party(address account) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(account)));
    }

    function _config() internal pure returns (Bridge.ValidatorConfig memory c) {
        (c.groupA, c.groupB) = (new address[](2), new address[](2));
        (c.groupA[0], c.groupA[1]) = (vm.addr(11), vm.addr(12));
        (c.groupB[0], c.groupB[1]) = (vm.addr(21), vm.addr(22));
        (c.quorumA, c.quorumB) = (2, 2);
    }

    function _evmConfig() internal pure returns (InterledgerBridge.ValidatorConfig memory) {
        return abi.decode(abi.encode(_config()), (InterledgerBridge.ValidatorConfig));
    }

    function _lock(Bridge source, address recipient, uint256 amount) internal returns (Bridge.Transfer memory) {
        vm.chainId(uint64(source.localChainId()));
        vm.startPrank(alice);
        source.token().approve(address(source), amount);
        bytes32 id = source.lockForBridge(
            _party(recipient),
            amount,
            amount,
            0,
            sha256(abi.encodePacked(SECRET)),
            uint64(block.timestamp + 30 minutes),
            uint64(block.timestamp + 90 minutes)
        );
        vm.stopPrank();
        return source.getTransfer(id);
    }

    function _register(Bridge destination, Bridge.Transfer memory t) internal {
        Bridge.Receipt memory r = _receipt(t, "lock");
        Bridge.Certificate memory c = _cert(destination, destination.LOCK_FINALIZED(), t, keccak256(abi.encode(r)));
        destination.registerTransfer(t, r, c);
    }

    function _process(Bridge source, Bridge.Transfer memory t) internal {
        Bridge.Receipt memory r = _receipt(t, "registry");
        bytes32 id = source.computeTransferId(t);
        Bridge.Certificate memory c = _cert(source, source.REGISTRY_FINALIZED(), t, keccak256(abi.encode(r)));
        source.markProcessing(id, r, c);
    }

    function _burn(Bridge source, Bridge.Transfer memory t) internal {
        bytes32 id = source.computeTransferId(t);
        (, bytes32 receiptHash) = source.deposits(id);
        Bridge.Certificate memory c = _cert(source, source.AUTHORIZE_BURN(), t, receiptHash);
        source.burnTransfer(id, SECRET, c);
    }

    function _mintFromBurn(Bridge destination, Bridge.Transfer memory t) internal {
        Bridge.BurnEvidence memory e = Bridge.BurnEvidence(_receipt(t, "burn"), 1);
        Bridge.Certificate memory c = _cert(destination, destination.BURN_FINALIZED(), t, keccak256(abi.encode(e)));
        destination.mintFromBurn(t, e, c);
    }

    function _complete(Bridge source, Bridge destination, Bridge.Transfer memory t) internal {
        _register(destination, t);
        _process(source, t);
        _burn(source, t);
        _mintFromBurn(destination, t);
    }

    function _receipt(Bridge.Transfer memory t, string memory what) internal pure returns (Bridge.Receipt memory) {
        return Bridge.Receipt(keccak256(abi.encode(t, what)), 1, 100, keccak256("block"));
    }

    /// @dev Also moves to the consuming bridge's chain.
    function _cert(Bridge bridge, bytes32 stage, Bridge.Transfer memory t, bytes32 evidence)
        internal
        virtual
        returns (Bridge.Certificate memory c)
    {
        vm.chainId(uint64(bridge.localChainId()));
        c.epoch = bridge.validatorEpoch();
        c.validUntil = uint64(block.timestamp + 1 days);
        bytes32 digest = bridge.attestationDigest(stage, bridge.computeTransferId(t), evidence, c.epoch, c.validUntil);
        c.signaturesA = _sign(digest, 11, 12);
        c.signaturesB = _sign(digest, 21, 22);
    }

    function _sign(bytes32 digest, uint256 k1, uint256 k2) internal pure returns (bytes[] memory sigs) {
        if (vm.addr(k1) > vm.addr(k2)) (k1, k2) = (k2, k1);
        sigs = new bytes[](2);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(k1, digest);
        sigs[0] = abi.encodePacked(r, s, v);
        (v, r, s) = vm.sign(k2, digest);
        sigs[1] = abi.encodePacked(r, s, v);
    }
}

contract InterledgerBridgeHederaTest is PairFixture {
    function testDeploymentBindsTokenAndController() public view {
        assertEq(address(hedera.token()), address(token));
        assertEq(address(hedera.controller()), address(controller));
        assertTrue(token.associated(address(hedera)));
    }

    function testConstructorRejectsBadConfiguration() public {
        vm.chainId(HEDERA);
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        new Bridge(admin, alice, ETHEREUM, _config(), bytes32(0), bytes32(0));
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        new Bridge(admin, address(controller), HEDERA, _config(), bytes32(0), bytes32(0));
        // Passing the token instead of the controller must fail.
        vm.expectRevert();
        new Bridge(admin, address(token), ETHEREUM, _config(), bytes32(0), bytes32(0));
    }

    /// @dev The full protocol, both ways, with the bridge fee on: it is paid once, at the destination.
    function testRoundTripWithTheEvmBridge() public {
        _setBridgeFee(100);
        uint256 total = token.totalSupply() + ethToken.totalSupply();

        Bridge.Transfer memory t = _lock(hedera, bob, 100 * UNIT);
        assertEq(t.amount, 100 * UNIT);
        assertEq(t.sourceToken, _party(address(token)));
        assertEq(token.balanceOf(address(hedera)), 100 * UNIT);
        _complete(hedera, ethereum, t);
        assertEq(ethToken.balanceOf(bob), 100 * UNIT);
        assertEq(token.totalSupply(), GENESIS - 100 * UNIT);

        t = _lock(ethereum, bob, 100 * UNIT);
        _complete(ethereum, hedera, t);
        assertEq(token.balanceOf(bob), 99 * UNIT);
        assertEq(token.balanceOf(fees), UNIT);
        assertEq(token.totalSupply() + ethToken.totalSupply(), total);
        assertEq(token.balanceOf(address(controller)), 0);
        assertEq(token.balanceOf(address(hedera)), 0);
        assertEq(token.allowance(address(hedera), address(controller)), 0);
    }

    /// @dev Registration is the last step before the source burns, so what could not be minted now is
    ///      refused there, and the sender is refunded instead of waiting for the administrator.
    function testRegistrationRefusesWhatCouldNotBeMintedNow() public {
        Bridge.Transfer memory t = _lock(ethereum, bob, 100 * UNIT);
        Bridge.Receipt memory r = _receipt(t, "lock");
        Bridge.Certificate memory c = _cert(hedera, hedera.LOCK_FINALIZED(), t, keccak256(abi.encode(r)));
        assertEq(controller.mintableBy(address(hedera)), controller.getMaxBridgeMintAmount());
        assertEq(controller.mintableBy(alice), 0);
        uint256 start = vm.snapshotState();

        vm.prank(admin);
        controller.pauseBridge();
        assertEq(controller.mintableBy(address(hedera)), 0);
        vm.expectRevert(Bridge.MintingClosed.selector);
        hedera.registerTransfer(t, r, c);
        vm.prank(admin);
        controller.unpauseBridge();
        hedera.registerTransfer(t, r, c);

        vm.revertToState(start);
        vm.prank(admin);
        controller.clearBridgeMinter();
        assertEq(controller.mintableBy(address(hedera)), 0);
        assertEq(controller.mintableBy(address(0)), 0);
        vm.expectRevert(Bridge.MintingClosed.selector);
        hedera.registerTransfer(t, r, c);

        vm.revertToState(start);
        vm.prank(admin);
        controller.setMaxBridgeMintAmount(100 * UNIT - 1);
        vm.expectRevert(Bridge.InvalidAmount.selector);
        hedera.registerTransfer(t, r, c);
        // The sender is not stranded: nothing was burned, and the lock is refunded at its deadline.
        vm.chainId(ETHEREUM);
        vm.warp(t.refundAfter);
        ethereum.refundDeposit(ethereum.computeTransferId(t));
        assertEq(ethToken.balanceOf(alice), 1_000 * UNIT);

        vm.revertToState(start);
        vm.prank(admin);
        controller.setMaxBridgeMintAmount(100 * UNIT);
        hedera.registerTransfer(t, r, c);
    }

    function testFuzzRefundIsExact(uint256 amount, bool processed) public {
        amount = bound(amount, 1, 1_000 * UNIT);
        Bridge.Transfer memory t = _lock(hedera, bob, amount);
        bytes32 id = hedera.computeTransferId(t);
        if (processed) {
            _register(ethereum, t);
            _process(hedera, t);
            vm.warp(t.burnBefore);
            hedera.cancelProcessing(id);
        } else {
            vm.expectRevert(Bridge.InvalidDeadline.selector);
            hedera.refundDeposit(id);
            vm.warp(t.refundAfter);
            hedera.refundDeposit(id);
        }
        assertEq(token.balanceOf(alice), 1_000 * UNIT);
        assertEq(token.balanceOf(address(hedera)), 0);
        assertEq(hedera.totalLocked(), 0);
        vm.expectRevert(Bridge.InvalidState.selector);
        hedera.refundDeposit(id);
    }

    /// @dev Losing the minter role must never trap a deposit, nor cost its owner anything.
    function testRefundWorksAfterTheMinterIsCleared() public {
        Bridge.Transfer memory t = _lock(hedera, bob, 100 * UNIT);
        vm.prank(admin);
        controller.clearBridgeMinter();
        vm.warp(t.refundAfter);
        hedera.refundDeposit(hedera.computeTransferId(t));
        assertEq(token.balanceOf(alice), 1_000 * UNIT);
        assertEq(hedera.totalLocked(), 0);
    }

    /// @dev The Hedera-specific guard: refuse before the burn, so the source can refund.
    function testUnpayableRecipientIsRefusedBeforeTheBurn() public {
        address stranger = makeAddr("stranger");
        Bridge.Transfer memory t = _lock(ethereum, stranger, 100 * UNIT);
        Bridge.Receipt memory r = _receipt(t, "lock");
        Bridge.Certificate memory c = _cert(hedera, hedera.LOCK_FINALIZED(), t, keccak256(abi.encode(r)));
        vm.expectRevert(
            abi.encodeWithSelector(
                Bridge.RecipientCannotReceive.selector, stranger, int64(Codes.TOKEN_NOT_ASSOCIATED_TO_ACCOUNT)
            )
        );
        hedera.registerTransfer(t, r, c);
        assertEq(uint8(hedera.getRegistry(hedera.computeTransferId(t)).status), 0);

        // Associating in time lets the same transfer go ahead.
        vm.prank(stranger);
        token.associate();
        _complete(ethereum, hedera, t);
        assertEq(token.balanceOf(stranger), 100 * UNIT);
    }

    function testOwnContractsAreNeverRecipients() public {
        address[3] memory bad = [address(hedera), address(token), address(controller)];
        for (uint256 i; i < bad.length; ++i) {
            Bridge.Transfer memory t = _lock(ethereum, bob, UNIT);
            t.recipient = _party(bad[i]);
            Bridge.Receipt memory r = _receipt(t, "lock");
            Bridge.Certificate memory c = _cert(hedera, hedera.LOCK_FINALIZED(), t, keccak256(abi.encode(r)));
            vm.expectRevert(Bridge.InvalidTransfer.selector);
            hedera.registerTransfer(t, r, c);
        }
    }

    function testMintRetriesIfTheRecipientDissociatesAfterRegistration() public {
        Bridge.Transfer memory t = _lock(ethereum, bob, 100 * UNIT);
        _register(hedera, t);
        _process(ethereum, t);
        _burn(ethereum, t);
        vm.prank(bob);
        token.dissociate();
        Bridge.BurnEvidence memory e = Bridge.BurnEvidence(_receipt(t, "burn"), 1);
        Bridge.Certificate memory c = _cert(hedera, hedera.BURN_FINALIZED(), t, keccak256(abi.encode(e)));
        vm.expectRevert();
        hedera.mintFromBurn(t, e, c);
        assertEq(hedera.totalMinted(), 0);
        vm.prank(bob);
        token.associate();
        hedera.mintFromBurn(t, e, c);
        assertEq(token.balanceOf(bob), 100 * UNIT);
        vm.expectRevert(Bridge.InvalidState.selector);
        hedera.mintFromBurn(t, e, c);
    }

    function testEveryCertificateIsChecked() public {
        Bridge.Transfer memory t = _lock(ethereum, bob, 100 * UNIT);
        Bridge.Receipt memory r = _receipt(t, "lock");
        // Signed for the other chain's bridge.
        Bridge.Certificate memory c = _cert(ethereum, hedera.LOCK_FINALIZED(), t, keccak256(abi.encode(r)));
        vm.chainId(HEDERA);
        vm.expectRevert(Bridge.InvalidSignature.selector);
        hedera.registerTransfer(t, r, c);

        _register(hedera, t);
        Bridge.BurnEvidence memory e = Bridge.BurnEvidence(_receipt(t, "burn"), 1);
        c = _cert(hedera, hedera.LOCK_FINALIZED(), t, keccak256(abi.encode(e)));
        vm.expectRevert(Bridge.InvalidSignature.selector);
        hedera.mintFromBurn(t, e, c);
        c = _cert(hedera, hedera.BURN_FINALIZED(), t, keccak256(abi.encode(e)));
        c.signaturesB = new bytes[](0);
        vm.expectRevert(Bridge.InvalidCertificate.selector);
        hedera.mintFromBurn(t, e, c);
        c.signaturesB = c.signaturesA;
        vm.expectRevert(Bridge.InvalidSignature.selector);
        hedera.mintFromBurn(t, e, c);
        assertEq(token.totalSupply(), GENESIS);
    }

    function testBurnNeedsTheSecretAndRunsOnce() public {
        Bridge.Transfer memory t = _lock(hedera, bob, 100 * UNIT);
        bytes32 id = hedera.computeTransferId(t);
        _register(ethereum, t);
        _process(hedera, t);
        (, bytes32 hash) = hedera.deposits(id);
        Bridge.Certificate memory c = _cert(hedera, hedera.AUTHORIZE_BURN(), t, hash);
        vm.expectRevert(Bridge.InvalidPreimage.selector);
        hedera.burnTransfer(id, bytes32(0), c);
        hedera.burnTransfer(id, SECRET, c);
        vm.expectRevert(Bridge.InvalidState.selector);
        hedera.burnTransfer(id, SECRET, c);
        assertEq(token.totalSupply(), GENESIS - 100 * UNIT);
    }

    function testAdministratorRecoversOnlyExcess() public {
        _lock(hedera, bob, 100 * UNIT);
        vm.prank(alice);
        token.transfer(address(hedera), 50 * UNIT);
        vm.deal(address(hedera), 7);
        vm.prank(alice);
        vm.expectRevert(_missingRole(alice, bytes32(0)));
        hedera.recoverExcess(alice);
        vm.startPrank(admin);
        hedera.recoverExcess(bob);
        assertEq(token.balanceOf(bob), 50 * UNIT);
        assertEq(token.balanceOf(address(hedera)), 100 * UNIT);
        vm.expectRevert(Bridge.InvalidAmount.selector);
        hedera.recoverExcess(bob);
        hedera.recoverHbar(payable(bob));
        vm.stopPrank();
        assertEq(bob.balance, 7);
    }

    function testValidatorRotationWaitsAndGuardianCancels() public {
        vm.chainId(HEDERA);
        Bridge.ValidatorConfig memory next = _config();
        (next.groupA, next.groupB) = (next.groupB, next.groupA);
        vm.startPrank(admin);
        hedera.proposeValidators(next);
        hedera.grantRole(hedera.GUARDIAN_ROLE(), bob);
        vm.stopPrank();
        vm.expectRevert(abi.encodeWithSelector(Bridge.ProposalNotReady.selector, block.timestamp + 2 days));
        hedera.activateValidators();
        vm.prank(bob);
        hedera.cancelValidatorProposal();
        vm.prank(admin);
        hedera.proposeValidators(next);
        vm.warp(block.timestamp + 2 days);
        hedera.activateValidators();
        assertEq(hedera.validatorEpoch(), 2);
        assertEq(hedera.validatorGroup(vm.addr(11)), 2);
    }
}

/// @dev Replacing the bridge on Hedera while a transfer from Ethereum is under way. The controller lets
///      one bridge mint, so the old one cannot finish it; the new bridge, built to know the one it
///      replaces, does.
contract InterledgerBridgeHederaReplacementTest is PairFixture {
    Bridge internal newEthereum;
    Bridge internal newHedera;

    /// @dev Burned on Ethereum for the old Hedera bridge, and not minted yet.
    function _burnedForTheOldBridge() internal returns (Bridge.Transfer memory t) {
        t = _lock(ethereum, bob, 100 * UNIT);
        _register(hedera, t);
        _process(ethereum, t);
        _burn(ethereum, t);
    }

    /// @dev A new pair of bridges; the one on Hedera replaces `hedera` and is appointed.
    function _replace() internal {
        vm.chainId(ETHEREUM);
        newEthereum = Bridge(
            address(
                new InterledgerBridge(
                    admin, address(ethToken), HEDERA, _evmConfig(), _party(address(ethereum)), _party(address(hedera))
                )
            )
        );
        vm.chainId(HEDERA);
        newHedera = _replacement(_party(address(hedera)), _party(address(ethereum)));
        vm.startPrank(admin);
        newHedera.setCounterpart(_party(address(newEthereum)), _party(address(ethToken)));
        controller.proposeBridgeMinter(address(newHedera));
        vm.warp(block.timestamp + 2 days);
        controller.activateBridgeMinter();
        vm.stopPrank();
    }

    function _replacement(bytes32 old, bytes32 there) internal returns (Bridge) {
        return new Bridge(admin, address(controller), ETHEREUM, _config(), old, there);
    }

    function _evidence(Bridge.Transfer memory t) internal pure returns (Bridge.BurnEvidence memory) {
        return Bridge.BurnEvidence(_receipt(t, "burn"), 1);
    }

    function _burnCert(Bridge bridge, Bridge.Transfer memory t, Bridge.BurnEvidence memory e)
        internal
        returns (Bridge.Certificate memory)
    {
        return _cert(bridge, bridge.BURN_FINALIZED(), t, keccak256(abi.encode(e)));
    }

    function _inherit(Bridge bridge, Bridge.Transfer memory t) internal {
        Bridge.BurnEvidence memory e = _evidence(t);
        bridge.mintInherited(t, e, _burnCert(bridge, t, e));
    }

    /// @dev Attested by both groups; only the route stands in the way.
    function _expectNotInherited(Bridge bridge, Bridge.Transfer memory t) internal {
        Bridge.BurnEvidence memory e = _evidence(t);
        Bridge.Certificate memory c = _burnCert(bridge, t, e);
        vm.expectRevert(Bridge.InvalidTransfer.selector);
        bridge.mintInherited(t, e, c);
    }

    function _expectAlreadyMinted(Bridge bridge, Bridge.Transfer memory t, Bridge.BurnEvidence memory e) internal {
        Bridge.Certificate memory c = _burnCert(bridge, t, e);
        vm.expectRevert(
            abi.encodeWithSelector(Controller.BridgeTransferAlreadyMinted.selector, bridge.computeTransferId(t))
        );
        bridge.mintInherited(t, e, c);
    }

    /// @dev A memory struct is assigned by reference; changing one field needs a copy.
    function _copy(Bridge.Transfer memory t) internal pure returns (Bridge.Transfer memory) {
        return abi.decode(abi.encode(t), (Bridge.Transfer));
    }

    function testTheOldBridgeCannotMintOnceReplaced() public {
        Bridge.Transfer memory t = _burnedForTheOldBridge();
        _replace();
        Bridge.BurnEvidence memory e = _evidence(t);
        Bridge.Certificate memory c = _burnCert(hedera, t, e);
        vm.expectRevert(_missingRole(address(hedera), minterRole));
        hedera.mintFromBurn(t, e, c);
    }

    function testTheNewBridgeMintsWhatWasBurnedForTheOldOne() public {
        _setBridgeFee(100);
        Bridge.Transfer memory t = _burnedForTheOldBridge();
        bytes32 id = ethereum.computeTransferId(t);
        _replace();
        Bridge.BurnEvidence memory e = _evidence(t);
        Bridge.Certificate memory c = _burnCert(newHedera, t, e);

        vm.expectEmit(address(newHedera));
        emit Bridge.TransferInherited(id, bob, 100 * UNIT, 99 * UNIT, UNIT, e);
        newHedera.mintInherited(t, e, c);

        assertEq(token.balanceOf(bob), 99 * UNIT);
        assertEq(token.balanceOf(fees), UNIT);
        assertEq(token.totalSupply(), GENESIS + 100 * UNIT);
        assertEq(newHedera.totalInherited(), 100 * UNIT);
        assertEq(newHedera.totalMinted(), 0);
        assertEq(token.balanceOf(address(newHedera)), 0);
        // The controller knows the transfer under the ID that names the old bridge.
        assertEq(t.destinationBridge, _party(address(hedera)));
        assertEq(controller.getBridgeMintRecords(id).recipient, bob);
    }

    function testAnInheritedTransferIsMintedOnce() public {
        Bridge.Transfer memory t = _burnedForTheOldBridge();
        _replace();
        _inherit(newHedera, t);

        // Not again by the new bridge, with the same burn or another one.
        _expectAlreadyMinted(newHedera, t, _evidence(t));
        _expectAlreadyMinted(newHedera, t, Bridge.BurnEvidence(_receipt(t, "another burn"), 1));

        // And not by the old bridge, should it ever be appointed again.
        vm.prank(admin);
        controller.proposeBridgeMinter(address(hedera));
        vm.warp(block.timestamp + 2 days);
        controller.activateBridgeMinter();
        Bridge.BurnEvidence memory e = _evidence(t);
        Bridge.Certificate memory c = _burnCert(hedera, t, e);
        vm.expectRevert(
            abi.encodeWithSelector(Controller.BridgeTransferAlreadyMinted.selector, hedera.computeTransferId(t))
        );
        hedera.mintFromBurn(t, e, c);
        assertEq(token.totalSupply(), GENESIS + 100 * UNIT);
    }

    function testWhatTheOldBridgeMintedIsNotInherited() public {
        Bridge.Transfer memory t = _burnedForTheOldBridge();
        _mintFromBurn(hedera, t);
        _replace();
        _expectAlreadyMinted(newHedera, t, _evidence(t));
        _expectAlreadyMinted(newHedera, t, Bridge.BurnEvidence(_receipt(t, "another burn"), 1));
        assertEq(token.totalSupply(), GENESIS + 100 * UNIT);
    }

    /// @dev One source burn is minted once, under whichever transfer ID and by whichever bridge.
    function testABurnTheOldBridgeMintedBacksNoInheritedTransfer() public {
        Bridge.Transfer memory first = _burnedForTheOldBridge();
        Bridge.Transfer memory second = _burnedForTheOldBridge();
        _mintFromBurn(hedera, first);
        _replace();
        Bridge.BurnEvidence memory e = _evidence(first);
        Bridge.Certificate memory c = _burnCert(newHedera, second, e);
        bytes32 burnId = controller.computeSourceBurnId(ETHEREUM, e.receipt.transactionReference, 1);
        vm.expectRevert(
            abi.encodeWithSelector(Controller.SourceBurnAlreadyMinted.selector, burnId, hedera.computeTransferId(first))
        );
        newHedera.mintInherited(second, e, c);
    }

    function testInheritsOnlyTransfersForTheBridgeItReplaced() public {
        Bridge.Transfer memory t = _burnedForTheOldBridge();
        _replace();

        Bridge.Transfer memory own = _copy(t);
        own.sourceBridge = _party(address(newEthereum));
        own.destinationBridge = _party(address(newHedera));
        _expectNotInherited(newHedera, own);

        Bridge.Transfer memory fromTheNewPair = _copy(t);
        fromTheNewPair.sourceBridge = _party(address(newEthereum));
        _expectNotInherited(newHedera, fromTheNewPair);

        Bridge.Transfer memory toItself = _copy(t);
        toItself.destinationBridge = _party(address(newHedera));
        _expectNotInherited(newHedera, toItself);

        Bridge.Transfer memory toAnother = _copy(t);
        toAnother.destinationBridge = _party(makeAddr("another bridge"));
        _expectNotInherited(newHedera, toAnother);

        Bridge.Transfer memory otherToken = _copy(t);
        otherToken.sourceToken = _party(makeAddr("another token"));
        _expectNotInherited(newHedera, otherToken);

        Bridge.Transfer memory otherLocalToken = _copy(t);
        otherLocalToken.destinationToken = _party(address(controller));
        _expectNotInherited(newHedera, otherLocalToken);

        Bridge.Transfer memory otherChain = _copy(t);
        otherChain.sourceChainId = 10;
        _expectNotInherited(newHedera, otherChain);

        Bridge.Transfer memory toOtherChain = _copy(t);
        toOtherChain.destinationChainId = 296;
        _expectNotInherited(newHedera, toOtherChain);

        address[3] memory own3 = [address(newHedera), address(token), address(controller)];
        for (uint256 i; i < own3.length; ++i) {
            Bridge.Transfer memory toOwnContract = _copy(t);
            toOwnContract.recipient = _party(own3[i]);
            _expectNotInherited(newHedera, toOwnContract);
        }

        Bridge.Transfer memory noAccount = _copy(t);
        noAccount.recipient = keccak256("no account");
        _expectNotInherited(newHedera, noAccount);

        Bridge.Transfer memory tooLittle = _copy(t);
        tooLittle.minimumRecipientAmount = t.amount + 1;
        _expectNotInherited(newHedera, tooLittle);

        Bridge.Transfer memory badDeadlines = _copy(t);
        badDeadlines.burnBefore = t.refundAfter;
        _expectNotInherited(newHedera, badDeadlines);

        // The transfer itself is fine.
        assertEq(token.totalSupply(), GENESIS);
        _inherit(newHedera, t);
        assertEq(token.balanceOf(bob), 100 * UNIT);
    }

    function testABridgeThatReplacesNoneInheritsNothing() public {
        Bridge.Transfer memory t = _burnedForTheOldBridge();
        assertEq(hedera.predecessor(), bytes32(0));
        assertEq(hedera.predecessorCounterpart(), bytes32(0));
        _expectNotInherited(hedera, t);
        // Nor a transfer that names nobody, which is what its empty predecessor would match.
        Bridge.Transfer memory nobody = _copy(t);
        (nobody.sourceBridge, nobody.destinationBridge) = (bytes32(0), bytes32(0));
        _expectNotInherited(hedera, nobody);
    }

    function testAnUnpairedBridgeInheritsNothing() public {
        Bridge.Transfer memory t = _burnedForTheOldBridge();
        vm.chainId(HEDERA);
        Bridge unpaired = _replacement(_party(address(hedera)), _party(address(ethereum)));
        _expectNotInherited(unpaired, t);
    }

    function testInheritingNeedsBothGroupsOfTheNewBridge() public {
        Bridge.Transfer memory t = _burnedForTheOldBridge();
        _replace();
        Bridge.BurnEvidence memory e = _evidence(t);

        Bridge.Certificate memory c = _burnCert(newHedera, t, e);
        c.signaturesB = new bytes[](0);
        vm.expectRevert(Bridge.InvalidCertificate.selector);
        newHedera.mintInherited(t, e, c);
        c = _burnCert(newHedera, t, e);
        c.signaturesA = c.signaturesB;
        vm.expectRevert(Bridge.InvalidSignature.selector);
        newHedera.mintInherited(t, e, c);

        // What the old bridge's validators signed is for the old bridge.
        c = _burnCert(hedera, t, e);
        vm.expectRevert(Bridge.InvalidSignature.selector);
        newHedera.mintInherited(t, e, c);

        // Nor does another stage do, or other evidence, or a receipt that names no burn.
        c = _cert(newHedera, newHedera.REFUND_FINALIZED(), t, keccak256(abi.encode(e)));
        vm.expectRevert(Bridge.InvalidSignature.selector);
        newHedera.mintInherited(t, e, c);
        c = _burnCert(newHedera, t, Bridge.BurnEvidence(_receipt(t, "another burn"), 1));
        vm.expectRevert(Bridge.InvalidSignature.selector);
        newHedera.mintInherited(t, e, c);
        e.receipt.transactionReference = bytes32(0);
        c = _burnCert(newHedera, t, e);
        vm.expectRevert(Bridge.InvalidReceipt.selector);
        newHedera.mintInherited(t, e, c);

        vm.chainId(ETHEREUM);
        vm.expectRevert(Bridge.WrongChain.selector);
        newHedera.mintInherited(t, e, c);
        assertEq(token.totalSupply(), GENESIS);
    }

    function testThePauseAndTheLimitHoldForInheritedTransfers() public {
        Bridge.Transfer memory t = _burnedForTheOldBridge();
        _replace();
        Bridge.BurnEvidence memory e = _evidence(t);
        Bridge.Certificate memory c = _burnCert(newHedera, t, e);

        vm.prank(admin);
        controller.pauseBridge();
        vm.expectRevert(Controller.BridgeMintingPaused.selector);
        newHedera.mintInherited(t, e, c);
        vm.startPrank(admin);
        controller.unpauseBridge();
        controller.setMaxBridgeMintAmount(99 * UNIT);
        vm.stopPrank();
        vm.expectRevert(abi.encodeWithSelector(Controller.BridgeMintAmountTooHigh.selector, 100 * UNIT, 99 * UNIT));
        newHedera.mintInherited(t, e, c);
        assertEq(newHedera.totalInherited(), 0);

        vm.prank(admin);
        controller.proposeMaxBridgeMintAmount(100 * UNIT);
        vm.warp(block.timestamp + 2 days);
        controller.activateMaxBridgeMintAmount();
        _inherit(newHedera, t);
        assertEq(token.balanceOf(bob), 100 * UNIT);
    }

    /// @dev Nothing was registered here, so the recipient was never checked by this bridge.
    function testInheritedMintRetriesOnceTheRecipientCanReceive() public {
        Bridge.Transfer memory t = _burnedForTheOldBridge();
        _replace();
        vm.prank(bob);
        token.dissociate();
        Bridge.BurnEvidence memory e = _evidence(t);
        Bridge.Certificate memory c = _burnCert(newHedera, t, e);
        vm.expectRevert(_htsFailure(IHts.transferToken.selector, Codes.TOKEN_NOT_ASSOCIATED_TO_ACCOUNT));
        newHedera.mintInherited(t, e, c);
        assertEq(newHedera.totalInherited(), 0);
        vm.prank(bob);
        token.associate();
        newHedera.mintInherited(t, e, c);
        assertEq(token.balanceOf(bob), 100 * UNIT);
    }

    function testWhatIsLockedInTheOldBridgeIsRefunded() public {
        Bridge.Transfer memory leaving = _lock(hedera, bob, 40 * UNIT);
        bytes32 id = hedera.computeTransferId(leaving);
        _replace();
        vm.warp(leaving.refundAfter);
        hedera.refundDeposit(id);
        assertEq(token.balanceOf(alice), 1_000 * UNIT);
        assertEq(hedera.totalLocked(), 0);
    }

    function testConstructorTakesBothPartsOfAPredecessorOrNeither() public {
        vm.chainId(HEDERA);
        bytes32 old = _party(address(hedera));
        bytes32 there = _party(address(ethereum));

        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        _replacement(old, bytes32(0));
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        _replacement(bytes32(0), there);
        // Not an EVM account, the token, the controller, and the new bridge itself.
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        _replacement(keccak256("no account"), there);
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        _replacement(_party(address(token)), there);
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        _replacement(_party(address(controller)), there);
        bytes32 self = _party(vm.computeCreateAddress(address(this), vm.getNonce(address(this))));
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        _replacement(self, there);

        Bridge bridge = _replacement(old, there);
        assertEq(bridge.predecessor(), old);
        assertEq(bridge.predecessorCounterpart(), there);
        assertEq(bridge.totalInherited(), 0);
    }
}
