// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {HederaResponseCodes as Codes} from "hiero-contracts/common/HederaResponseCodes.sol";
import {ChainTypes} from "xfn-evm/ChainTypes.sol";
import {FortisNetToken} from "xfn-evm/FortisNetToken.sol";
import {InterledgerBridge} from "xfn-evm/InterledgerBridge.sol";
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
        hedera = new Bridge(admin, address(controller), ETHEREUM, _config());

        vm.chainId(ETHEREUM);
        ethToken = new FortisNetToken(admin, GENESIS);
        ethereum = Bridge(address(new InterledgerBridge(admin, address(ethToken), HEDERA, _evmConfig())));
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
        returns (Bridge.Certificate memory c)
    {
        vm.chainId(uint64(bridge.localChainId()));
        c.epoch = bridge.validatorEpoch();
        c.validUntil = uint64(block.timestamp + 1 days);
        bytes32 digest = bridge.attestationDigest(stage, bridge.computeTransferId(t), evidence, c.epoch, c.validUntil);
        c.signaturesA = _sign(digest, 11, 12);
        c.signaturesB = _sign(digest, 21, 22);
    }

    function _sign(bytes32 digest, uint256 k1, uint256 k2) private pure returns (bytes[] memory sigs) {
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
        new Bridge(admin, alice, ETHEREUM, _config());
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        new Bridge(admin, address(controller), HEDERA, _config());
        // Passing the token instead of the controller must fail.
        vm.expectRevert();
        new Bridge(admin, address(token), ETHEREUM, _config());
    }

    /// @dev The full protocol, both ways, with every fee on: only the destination's bridge fee is paid.
    function testRoundTripWithTheEvmBridge() public {
        _setFees(200, 100);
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

    function testFuzzRefundIsExactUnderAnyFee(uint256 amount, uint16 bps, bool processed) public {
        amount = bound(amount, 1, 1_000 * UNIT);
        _setFees(bound(bps, 0, 200), 0);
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

    /// @dev Losing the minter role must never trap a deposit, even with a transfer fee set.
    function testRefundWorksAfterTheMinterIsCleared() public {
        _setFees(200, 0);
        Bridge.Transfer memory t = _lock(hedera, bob, 100 * UNIT);
        vm.prank(admin);
        controller.clearBridgeMinter();
        vm.warp(t.refundAfter);
        hedera.refundDeposit(hedera.computeTransferId(t));
        assertEq(token.balanceOf(alice), 998 * UNIT);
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
        _setFees(200, 0);
        _lock(hedera, bob, 100 * UNIT);
        vm.prank(alice);
        token.transfer(address(hedera), 50 * UNIT);
        vm.deal(address(hedera), 7);
        vm.prank(alice);
        vm.expectRevert(_missingRole(alice, bytes32(0)));
        hedera.recoverExcess(alice);
        vm.startPrank(admin);
        hedera.recoverExcess(bob);
        assertEq(token.balanceOf(bob), 49 * UNIT);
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
