// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {ChainTypes} from "xfn-evm/ChainTypes.sol";
import {FortisNetToken} from "xfn-evm/FortisNetToken.sol";
import {InterledgerHub as Hub} from "xfn-evm/InterledgerHub.sol";
import {InterledgerBridgeHedera as Bridge} from "../src/InterledgerBridgeHedera.sol";
import {ControllerFixture} from "./FortisNetTokenController.t.sol";
import {PairFixture} from "./InterledgerBridgeHedera.t.sol";

/// @dev Pairs the Hedera bridge with the unmodified `InterledgerHub`, which is how Hedera reaches every
///      other chain. The hub keeps an account of the XFN on Hedera; the Hedera bridge keeps none.
abstract contract HubFixture is PairFixture {
    uint64 internal constant HUB_CHAIN = 43114;
    uint256 internal constant DAILY = 1_000_000 * UNIT;

    Hub internal hub;
    FortisNetToken internal hubToken;

    /// @dev Everything but the hub's route, which each test opens with the supply it declares for Hedera.
    function setUp() public virtual override {
        vm.chainId(HEDERA);
        ControllerFixture.setUp();
        controller.mintGenesis();
        vm.prank(admin);
        token.transfer(alice, 1_000 * UNIT);
        hedera = new Bridge(admin, address(controller), HUB_CHAIN, _config(), bytes32(0), bytes32(0));

        vm.chainId(HUB_CHAIN);
        hubToken = new FortisNetToken(admin, GENESIS);
        hub = new Hub(admin, address(hubToken));
        vm.startPrank(admin);
        hubToken.transfer(alice, 1_000 * UNIT);
        hubToken.proposeChain(HEDERA, ChainTypes.EVM);
        hubToken.proposeBridgeMinter(address(hub));
        vm.chainId(HEDERA);
        controller.proposeChain(HUB_CHAIN, ChainTypes.EVM);
        controller.proposeBridgeMinter(address(hedera));
        vm.warp(block.timestamp + 2 days);
        controller.activateChain(HUB_CHAIN);
        controller.activateBridgeMinter();
        hedera.setCounterpart(_party(address(hub)), _party(address(hubToken)));
        vm.chainId(HUB_CHAIN);
        hubToken.activateChain(HEDERA);
        hubToken.activateBridgeMinter();
        vm.stopPrank();
    }

    function _route(Bridge bridge, uint256 addedSupply) internal view returns (Hub.RouteConfig memory config) {
        config.chainId = HEDERA;
        config.bridge = _party(address(bridge));
        // The HTS token, not the controller.
        config.token = _party(address(token));
        config.limits = Hub.ChainLimits(addedSupply, DAILY);
        config.validators = abi.decode(abi.encode(_config()), (Hub.ValidatorConfig));
    }

    function _openRoute(Bridge bridge, uint256 addedSupply) internal {
        vm.chainId(HUB_CHAIN);
        Hub.RouteConfig memory config = _route(bridge, addedSupply);
        vm.prank(admin);
        hub.proposeRoute(config);
        vm.warp(block.timestamp + 2 days);
        hub.activateRoute(config);
    }

    function _forHub(Bridge.Transfer memory t) internal pure returns (Hub.Transfer memory) {
        return abi.decode(abi.encode(t), (Hub.Transfer));
    }

    function _forBridge(Hub.Transfer memory t) internal pure returns (Bridge.Transfer memory) {
        return abi.decode(abi.encode(t), (Bridge.Transfer));
    }

    function _hubReceipt(Bridge.Transfer memory t, string memory what) internal pure returns (Hub.Receipt memory) {
        return abi.decode(abi.encode(_receipt(t, what)), (Hub.Receipt));
    }

    /// @dev Signed for the hub, with the epoch of the route that leads to `bridge`. Also moves to the hub's chain.
    function _hubCert(Bridge bridge, bytes32 stage, bytes32 id, bytes32 evidence)
        internal
        returns (Hub.Certificate memory c)
    {
        vm.chainId(HUB_CHAIN);
        c.epoch = hub.getRoute(hub.routeIdOf(HEDERA, _party(address(bridge)))).epoch;
        c.validUntil = uint64(block.timestamp + 1 days);
        bytes32 digest = hub.attestationDigest(stage, id, evidence, c.epoch, c.validUntil);
        c.signaturesA = _sign(digest, 11, 12);
        c.signaturesB = _sign(digest, 21, 22);
    }

    function _lockOnHub(address recipient, uint256 amount) internal returns (Bridge.Transfer memory) {
        vm.chainId(HUB_CHAIN);
        vm.startPrank(alice);
        hubToken.approve(address(hub), amount);
        bytes32 id = hub.lockForBridge(
            HEDERA,
            _party(recipient),
            amount,
            0,
            sha256(abi.encodePacked(SECRET)),
            uint64(block.timestamp + 30 minutes),
            uint64(block.timestamp + 90 minutes)
        );
        vm.stopPrank();
        (,, Hub.Transfer memory t) = hub.getDeposit(id);
        return _forBridge(t);
    }

    function _registerOnHub(Bridge from, Bridge.Transfer memory t) internal {
        Hub.Receipt memory r = _hubReceipt(t, "lock");
        bytes32 id = hub.computeTransferId(_forHub(t));
        Hub.Certificate memory c = _hubCert(from, hub.LOCK_FINALIZED(), id, keccak256(abi.encode(r)));
        hub.registerTransfer(_forHub(t), r, c);
    }

    function _mintOnHub(Bridge from, Bridge.Transfer memory t) internal {
        Hub.BurnEvidence memory e = Hub.BurnEvidence(_hubReceipt(t, "burn"), 1);
        bytes32 id = hub.computeTransferId(_forHub(t));
        Hub.Certificate memory c = _hubCert(from, hub.BURN_FINALIZED(), id, keccak256(abi.encode(e)));
        hub.mintFromBurn(_forHub(t), e, c);
    }

    /// @dev Steps 3 and 4 on the hub, for a transfer that was registered on `to`.
    function _burnOnHub(Bridge to, Bridge.Transfer memory t) internal {
        Hub.Receipt memory r = _hubReceipt(t, "registry");
        bytes32 id = hub.computeTransferId(_forHub(t));
        bytes32 receiptHash = keccak256(abi.encode(r));
        Hub.Certificate memory c = _hubCert(to, hub.REGISTRY_FINALIZED(), id, receiptHash);
        hub.markProcessing(id, r, c);
        c = _hubCert(to, hub.AUTHORIZE_BURN(), id, receiptHash);
        hub.burnTransfer(id, SECRET, c);
    }

    function _toHub(Bridge from, Bridge.Transfer memory t) internal {
        _registerOnHub(from, t);
        _process(from, t);
        _burn(from, t);
        _mintOnHub(from, t);
    }

    function _fromHub(Bridge to, Bridge.Transfer memory t) internal {
        _register(to, t);
        _burnOnHub(to, t);
        _mintFromBurn(to, t);
    }
}

contract HubPairingTest is HubFixture {
    /// @dev One protocol: the hub and the Hedera bridge give a transfer the same ID, and XFN goes both
    ///      ways with the bridge fee on. The hub's account of Hedera follows every step.
    function testRoundTripWithTheHub() public {
        _openRoute(hedera, GENESIS);
        _setBridgeFee(100);
        uint256 total = token.totalSupply() + hubToken.totalSupply();
        assertEq(hub.getChain(HEDERA).supply, GENESIS);

        Bridge.Transfer memory t = _lock(hedera, bob, 100 * UNIT);
        assertEq(hub.computeTransferId(_forHub(t)), hedera.computeTransferId(t));
        _toHub(hedera, t);
        assertEq(hubToken.balanceOf(bob), 100 * UNIT);
        assertEq(token.totalSupply(), GENESIS - 100 * UNIT);
        assertEq(hub.getChain(HEDERA).supply, GENESIS - 100 * UNIT);

        t = _lockOnHub(bob, 300 * UNIT);
        assertEq(t.destinationBridge, _party(address(hedera)));
        assertEq(t.destinationToken, _party(address(token)));
        _fromHub(hedera, t);
        assertEq(token.balanceOf(bob), 297 * UNIT);
        assertEq(token.balanceOf(fees), 3 * UNIT);
        assertEq(hub.getChain(HEDERA).supply, GENESIS + 200 * UNIT);
        // What the hub believes is on Hedera is what is there.
        assertEq(hub.getChain(HEDERA).supply, token.totalSupply());
        assertEq(token.totalSupply() + hubToken.totalSupply(), total);
        assertEq(token.balanceOf(address(hedera)), 0);
        assertEq(hub.totalLocked(), 0);
    }

    /// @dev Hedera's genesis supply was not sent there by the hub. Unless the route declares it, none of
    ///      it can leave Hedera: the hub refuses the registration, so nothing is burned and the sender is
    ///      refunded. Declaring it later opens the way.
    function testGenesisLeavesHederaOnlyIfTheHubWasToldOfIt() public {
        _openRoute(hedera, 0);
        Bridge.Transfer memory t = _lock(hedera, bob, 100 * UNIT);
        Hub.Receipt memory r = _hubReceipt(t, "lock");
        bytes32 id = hub.computeTransferId(_forHub(t));
        Hub.Certificate memory c = _hubCert(hedera, hub.LOCK_FINALIZED(), id, keccak256(abi.encode(r)));
        vm.expectRevert(abi.encodeWithSelector(Hub.SupplyExceeded.selector, HEDERA, 100 * UNIT, 0));
        hub.registerTransfer(_forHub(t), r, c);
        vm.chainId(HEDERA);
        vm.warp(t.refundAfter);
        hedera.refundDeposit(hedera.computeTransferId(t));
        assertEq(token.balanceOf(alice), 1_000 * UNIT);

        vm.chainId(HUB_CHAIN);
        Hub.ChainLimits memory limits = Hub.ChainLimits(GENESIS, DAILY);
        vm.prank(admin);
        hub.proposeLimits(HEDERA, limits);
        vm.warp(block.timestamp + 2 days);
        hub.activateLimits(HEDERA, limits);
        t = _lock(hedera, bob, 100 * UNIT);
        _toHub(hedera, t);
        assertEq(hubToken.balanceOf(bob), 100 * UNIT);
        assertEq(hub.getChain(HEDERA).supply, token.totalSupply());
    }

    /// @dev What the hub sends is refused by Hedera while it could not be minted there, before the hub burns.
    function testTheHubBurnsNothingThatHederaCouldNotMint() public {
        _openRoute(hedera, GENESIS);
        Bridge.Transfer memory t = _lockOnHub(bob, 100 * UNIT);
        vm.prank(admin);
        controller.pauseBridge();
        Bridge.Receipt memory r = _receipt(t, "lock");
        Bridge.Certificate memory c = _cert(hedera, hedera.LOCK_FINALIZED(), t, keccak256(abi.encode(r)));
        vm.expectRevert(Bridge.MintingClosed.selector);
        hedera.registerTransfer(t, r, c);
        vm.chainId(HUB_CHAIN);
        vm.warp(t.refundAfter);
        hub.refundDeposit(hub.computeTransferId(_forHub(t)));
        assertEq(hubToken.balanceOf(alice), 1_000 * UNIT);
        assertEq(hubToken.totalSupply(), GENESIS);
    }

    /// @dev A new Hedera bridge under the same hub: it names the hub as the old bridge's counterpart and as
    ///      its own. What the hub burned for the old bridge is minted by the new one, what is locked in the
    ///      old one is refunded, the hub sends nothing new to the old one, and the account of Hedera carries over.
    function testReplacingTheHederaBridgeUnderTheHub() public {
        _openRoute(hedera, GENESIS);
        old = hedera;
        vm.chainId(HEDERA);
        next = new Bridge(admin, address(controller), HUB_CHAIN, _config(), _party(address(old)), _party(address(hub)));
        vm.startPrank(admin);
        next.setCounterpart(_party(address(hub)), _party(address(hubToken)));
        controller.proposeBridgeMinter(address(next));
        vm.chainId(HUB_CHAIN);
        Hub.RouteConfig memory config = _route(next, 0);
        hub.proposeRoute(config);
        vm.stopPrank();
        vm.warp(block.timestamp + 2 days);

        // On their way when the bridge is replaced: one burned on the hub, one locked on Hedera.
        Bridge.Transfer memory arriving = _lockOnHub(bob, 100 * UNIT);
        _register(old, arriving);
        _burnOnHub(old, arriving);
        Bridge.Transfer memory leaving = _lock(old, bob, 40 * UNIT);
        uint256 believed = hub.getChain(HEDERA).supply;
        assertEq(believed, GENESIS + 100 * UNIT);

        vm.chainId(HEDERA);
        controller.activateBridgeMinter();
        vm.chainId(HUB_CHAIN);
        hub.activateRoute(config);
        assertEq(hub.getChain(HEDERA).supply, believed);
        assertEq(hub.getChain(HEDERA).activeRoute, hub.routeIdOf(HEDERA, _party(address(next))));

        _theNewBridgeMintsWhatWasBurnedForTheOld(arriving);
        assertEq(token.totalSupply(), believed);
        _theOldBridgeOnlyRefunds(leaving);

        // Both ways over the new route.
        Bridge.Transfer memory t = _lockOnHub(bob, 50 * UNIT);
        assertEq(t.destinationBridge, _party(address(next)));
        _fromHub(next, t);
        t = _lock(next, bob, 20 * UNIT);
        _toHub(next, t);
        assertEq(token.balanceOf(bob), 150 * UNIT);
        assertEq(hubToken.balanceOf(bob), 20 * UNIT);
        assertEq(hub.getChain(HEDERA).supply, token.totalSupply());
        assertEq(token.totalSupply() + hubToken.totalSupply(), 2 * GENESIS);
    }

    Bridge private old;
    Bridge private next;

    /// @dev The old bridge can no longer mint; the new one mints the same transfer, once.
    function _theNewBridgeMintsWhatWasBurnedForTheOld(Bridge.Transfer memory arriving) private {
        Bridge.BurnEvidence memory e = Bridge.BurnEvidence(_receipt(arriving, "burn"), 1);
        Bridge.Certificate memory c = _cert(old, old.BURN_FINALIZED(), arriving, keccak256(abi.encode(e)));
        vm.expectRevert();
        old.mintFromBurn(arriving, e, c);
        c = _cert(next, next.BURN_FINALIZED(), arriving, keccak256(abi.encode(e)));
        next.mintInherited(arriving, e, c);
        assertEq(token.balanceOf(bob), 100 * UNIT);
        vm.expectRevert();
        next.mintInherited(arriving, e, c);
    }

    /// @dev The hub takes nothing new from the old bridge, so what is locked there is refunded.
    function _theOldBridgeOnlyRefunds(Bridge.Transfer memory leaving) private {
        Hub.Receipt memory r = _hubReceipt(leaving, "lock");
        bytes32 id = hub.computeTransferId(_forHub(leaving));
        Hub.Certificate memory c = _hubCert(old, hub.LOCK_FINALIZED(), id, keccak256(abi.encode(r)));
        vm.expectRevert(
            abi.encodeWithSelector(Hub.RouteReplaced.selector, hub.routeIdOf(HEDERA, _party(address(next))))
        );
        hub.registerTransfer(_forHub(leaving), r, c);
        vm.chainId(HEDERA);
        vm.warp(leaving.refundAfter);
        old.refundDeposit(old.computeTransferId(leaving));
        assertEq(token.balanceOf(alice), 1_000 * UNIT);
    }
}
