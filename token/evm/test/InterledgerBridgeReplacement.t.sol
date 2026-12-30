// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {BridgeTestFixture} from "./helpers/BridgeTestFixture.sol";
import {InterledgerBridge as Bridge} from "../src/InterledgerBridge.sol";
import {FortisNetToken} from "../src/FortisNetToken.sol";
import {TokenConfig} from "./helpers/TokenConfig.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";

using TokenConfig for FortisNetToken;

/// @dev Replacing the bridge on Base while a transfer from Ethereum is under way. The token lets one
///      bridge mint, so the old one cannot finish it; the new bridge, built to know the one it
///      replaces, does.
contract InterledgerBridgeReplacementTest is BridgeTestFixture {
    Bridge internal newEthBridge;
    Bridge internal newBaseBridge;

    /// Burned on Ethereum for the old Base bridge, and not minted yet.
    function _burnedForTheOldBridge() internal returns (Bridge.Transfer memory t) {
        t = _lock(100 * UNIT);
        bytes32 id = ethBridge.computeTransferId(t);
        _register(baseBridge, t);
        _process(ethBridge, id);
        _burn(ethBridge, id);
    }

    /// A new pair of bridges; the one on Base replaces `baseBridge` and is appointed.
    function _replace() internal {
        vm.chainId(1);
        newEthBridge = new Bridge(
            address(this), address(ethToken), 8453, _config(), _party(address(ethBridge)), _party(address(baseBridge))
        );
        vm.chainId(8453);
        newBaseBridge = new Bridge(
            address(this), address(baseToken), 1, _config(), _party(address(baseBridge)), _party(address(ethBridge))
        );
        newBaseBridge.setCounterpart(_party(address(newEthBridge)), _party(address(ethToken)));
        baseToken.appointBridgeMinter(address(newBaseBridge));
    }

    function _inherit(Bridge bridge, Bridge.Transfer memory t, Bridge.BurnEvidence memory evidence) internal {
        vm.chainId(bridge.localChainId());
        Bridge.Certificate memory c =
            _cert(bridge, bridge.BURN_FINALIZED(), bridge.computeTransferId(t), keccak256(abi.encode(evidence)));
        bridge.mintInherited(t, evidence, c);
    }

    function testTheOldBridgeCannotMintOnceReplaced() public {
        Bridge.Transfer memory t = _burnedForTheOldBridge();
        _replace();
        Bridge.BurnEvidence memory evidence = _evidence(900 * UNIT);
        Bridge.Certificate memory c = _cert(
            baseBridge, baseBridge.BURN_FINALIZED(), baseBridge.computeTransferId(t), keccak256(abi.encode(evidence))
        );
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector,
                address(baseBridge),
                baseToken.BRIDGE_MINTER_ROLE()
            )
        );
        baseBridge.mintFromBurn(t, evidence, c);
    }

    function testTheNewBridgeMintsWhatWasBurnedForTheOldOne() public {
        Bridge.Transfer memory t = _burnedForTheOldBridge();
        bytes32 id = ethBridge.computeTransferId(t);
        _replace();
        Bridge.BurnEvidence memory evidence = _evidence(900 * UNIT);

        vm.expectEmit(address(newBaseBridge));
        emit Bridge.TransferInherited(id, alice, 100 * UNIT, 100 * UNIT, 0, evidence);
        _inherit(newBaseBridge, t, evidence);

        assertEq(baseToken.balanceOf(alice), 100 * UNIT);
        assertEq(baseToken.totalSupply(), 100 * UNIT);
        assertEq(newBaseBridge.totalInherited(), 100 * UNIT);
        assertEq(newBaseBridge.totalMinted(), 0);
        // The token knows the transfer under the ID that names the old bridge.
        assertEq(t.destinationBridge, _party(address(baseBridge)));
        assertEq(baseToken.getBridgeMintRecords(id).recipient, alice);
    }

    function testAnInheritedTransferIsMintedOnce() public {
        Bridge.Transfer memory t = _burnedForTheOldBridge();
        bytes32 id = ethBridge.computeTransferId(t);
        _replace();
        _inherit(newBaseBridge, t, _evidence(900 * UNIT));

        // Not again by the new bridge, with the same burn or another one.
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.BridgeTransferAlreadyMinted.selector, id));
        this.inherit(newBaseBridge, t, _evidence(900 * UNIT));
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.BridgeTransferAlreadyMinted.selector, id));
        this.inherit(newBaseBridge, t, _evidenceFor(id, 900 * UNIT));

        // And not by the old bridge, should it ever be appointed again.
        baseToken.appointBridgeMinter(address(baseBridge));
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.BridgeTransferAlreadyMinted.selector, id));
        this.mint(baseBridge, t);
    }

    function testWhatTheOldBridgeMintedIsNotInherited() public {
        Bridge.Transfer memory t = _burnedForTheOldBridge();
        bytes32 id = ethBridge.computeTransferId(t);
        _mint(baseBridge, t);
        _replace();
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.BridgeTransferAlreadyMinted.selector, id));
        this.inherit(newBaseBridge, t, _evidenceFor(id, 900 * UNIT));
        assertEq(baseToken.totalSupply(), 100 * UNIT);
    }

    function testInheritsOnlyTransfersForTheBridgeItReplaced() public {
        Bridge.Transfer memory t = _burnedForTheOldBridge();
        _replace();
        Bridge.BurnEvidence memory evidence = _evidence(900 * UNIT);

        // Each of these is attested by both groups; only the route stands in the way.
        Bridge.Transfer memory own = _copy(t);
        own.sourceBridge = _party(address(newEthBridge));
        own.destinationBridge = _party(address(newBaseBridge));
        _expectNotInherited(newBaseBridge, own, evidence);

        Bridge.Transfer memory fromTheNewPair = _copy(t);
        fromTheNewPair.sourceBridge = _party(address(newEthBridge));
        _expectNotInherited(newBaseBridge, fromTheNewPair, evidence);

        Bridge.Transfer memory toAnother = _copy(t);
        toAnother.destinationBridge = _party(makeAddr("another bridge"));
        _expectNotInherited(newBaseBridge, toAnother, evidence);

        Bridge.Transfer memory otherToken = _copy(t);
        otherToken.sourceToken = _party(makeAddr("another token"));
        _expectNotInherited(newBaseBridge, otherToken, evidence);

        Bridge.Transfer memory otherChain = _copy(t);
        otherChain.sourceChainId = 10;
        _expectNotInherited(newBaseBridge, otherChain, evidence);

        Bridge.Transfer memory toTheBridge = _copy(t);
        toTheBridge.recipient = _party(address(newBaseBridge));
        _expectNotInherited(newBaseBridge, toTheBridge, evidence);

        // The transfer itself is fine.
        _inherit(newBaseBridge, t, evidence);
    }

    function testABridgeThatReplacesNoneInheritsNothing() public {
        Bridge.Transfer memory t = _burnedForTheOldBridge();
        assertEq(baseBridge.predecessor(), bytes32(0));
        _expectNotInherited(baseBridge, t, _evidence(900 * UNIT));

        // Not even a transfer that names no bridges at all, as this bridge's empty predecessor would read.
        Bridge.Transfer memory unnamed = _copy(t);
        unnamed.sourceBridge = bytes32(0);
        unnamed.destinationBridge = bytes32(0);
        _expectNotInherited(baseBridge, unnamed, _evidence(900 * UNIT));
    }

    function testAnUnpairedBridgeInheritsNothing() public {
        Bridge.Transfer memory t = _burnedForTheOldBridge();
        vm.chainId(8453);
        Bridge unpaired = new Bridge(
            address(this), address(baseToken), 1, _config(), _party(address(baseBridge)), _party(address(ethBridge))
        );
        _expectNotInherited(unpaired, t, _evidence(900 * UNIT));
    }

    function testInheritingNeedsBothGroupsOfTheNewBridge() public {
        Bridge.Transfer memory t = _burnedForTheOldBridge();
        bytes32 id = ethBridge.computeTransferId(t);
        _replace();
        Bridge.BurnEvidence memory evidence = _evidence(900 * UNIT);
        vm.chainId(8453);

        Bridge.Certificate memory c =
            _cert(newBaseBridge, newBaseBridge.BURN_FINALIZED(), id, keccak256(abi.encode(evidence)));
        c.signaturesB = new bytes[](0);
        vm.expectRevert(Bridge.InvalidCertificate.selector);
        newBaseBridge.mintInherited(t, evidence, c);

        // What the old bridge's validators signed is for the old bridge.
        c = _cert(baseBridge, baseBridge.BURN_FINALIZED(), id, keccak256(abi.encode(evidence)));
        vm.expectRevert(Bridge.InvalidSignature.selector);
        newBaseBridge.mintInherited(t, evidence, c);

        // Nor does another stage do, or other evidence.
        c = _cert(newBaseBridge, newBaseBridge.REFUND_FINALIZED(), id, keccak256(abi.encode(evidence)));
        vm.expectRevert(Bridge.InvalidSignature.selector);
        newBaseBridge.mintInherited(t, evidence, c);
        c = _cert(newBaseBridge, newBaseBridge.BURN_FINALIZED(), id, keccak256(abi.encode(_evidence(1))));
        vm.expectRevert(Bridge.InvalidSignature.selector);
        newBaseBridge.mintInherited(t, evidence, c);
        assertEq(baseToken.totalSupply(), 0);
    }

    function testThePauseAndTheLimitHoldForInheritedTransfers() public {
        Bridge.Transfer memory t = _burnedForTheOldBridge();
        _replace();
        Bridge.BurnEvidence memory evidence = _evidence(900 * UNIT);

        baseToken.pauseBridge();
        vm.expectRevert(FortisNetToken.BridgeMintingPaused.selector);
        this.inherit(newBaseBridge, t, evidence);
        baseToken.unpauseBridge();

        baseToken.setMaxBridgeMintAmount(99 * UNIT);
        vm.expectRevert(abi.encodeWithSelector(FortisNetToken.BridgeMintAmountTooHigh.selector, 100 * UNIT, 99 * UNIT));
        this.inherit(newBaseBridge, t, evidence);
        baseToken.raiseMaxBridgeMintAmount(100 * UNIT);

        _inherit(newBaseBridge, t, evidence);
        assertEq(baseToken.balanceOf(alice), 100 * UNIT);
    }

    function testWhatIsLockedInTheOldBridgeIsRefunded() public {
        vm.chainId(8453);
        // Arrived earlier, and now on its way back through the old Base bridge.
        Bridge.Transfer memory arrived = _burnedForTheOldBridge();
        _mint(baseBridge, arrived);
        Bridge.Transfer memory back = _lockOn(baseBridge, baseToken, 40 * UNIT, alice);
        bytes32 id = baseBridge.computeTransferId(back);
        _replace();

        vm.chainId(8453);
        vm.warp(back.refundAfter);
        baseBridge.refundDeposit(id);
        assertEq(baseToken.balanceOf(alice), 100 * UNIT);
    }

    function testConstructorTakesBothPartsOfAPredecessorOrNeither() public {
        vm.chainId(8453);
        bytes32 old = _party(address(baseBridge));
        bytes32 there = _party(address(ethBridge));

        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        new Bridge(address(this), address(baseToken), 1, _config(), old, bytes32(0));
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        new Bridge(address(this), address(baseToken), 1, _config(), bytes32(0), there);
        // Not an EVM account, and the token itself.
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        new Bridge(address(this), address(baseToken), 1, _config(), keccak256("no account"), there);
        vm.expectRevert(Bridge.InvalidConfiguration.selector);
        new Bridge(address(this), address(baseToken), 1, _config(), _party(address(baseToken)), there);

        Bridge bridge = new Bridge(address(this), address(baseToken), 1, _config(), old, there);
        assertEq(bridge.predecessor(), old);
        assertEq(bridge.predecessorCounterpart(), there);
    }

    /// A memory struct is assigned by reference; changing one field needs a copy.
    function _copy(Bridge.Transfer memory t) internal pure returns (Bridge.Transfer memory) {
        return abi.decode(abi.encode(t), (Bridge.Transfer));
    }

    function _expectNotInherited(Bridge bridge, Bridge.Transfer memory t, Bridge.BurnEvidence memory evidence)
        internal
    {
        vm.chainId(bridge.localChainId());
        Bridge.Certificate memory c =
            _cert(bridge, bridge.BURN_FINALIZED(), bridge.computeTransferId(t), keccak256(abi.encode(evidence)));
        vm.expectRevert(Bridge.InvalidTransfer.selector);
        bridge.mintInherited(t, evidence, c);
    }

    /// External, so that `expectRevert` applies to the bridge's call and not to the signing before it.
    function inherit(Bridge bridge, Bridge.Transfer memory t, Bridge.BurnEvidence memory evidence) external {
        _inherit(bridge, t, evidence);
    }

    function mint(Bridge bridge, Bridge.Transfer memory t) external {
        _mint(bridge, t);
    }
}
