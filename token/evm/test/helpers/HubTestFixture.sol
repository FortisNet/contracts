// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Test} from "forge-std/Test.sol";
import {ChainTypes} from "../../src/ChainTypes.sol";
import {FortisNetToken} from "../../src/FortisNetToken.sol";
import {HubForwarder} from "../../src/HubForwarder.sol";
import {InterledgerBridge as Bridge} from "../../src/InterledgerBridge.sol";
import {InterledgerHub as Hub} from "../../src/InterledgerHub.sol";
import {TokenConfig} from "./TokenConfig.sol";

using TokenConfig for FortisNetToken;

/// @dev The hub on chain 1, and two other chains with the unmodified `InterledgerBridge`, each with its own validators.
///      Both structs are encoded alike, so a transfer goes from one contract's type to the other's through its bytes.
abstract contract HubTestFixture is Test {
    uint256 internal constant UNIT = 1e6;
    uint64 internal constant HUB = 1;
    uint64 internal constant BASE = 8453;
    uint64 internal constant AVAX = 43114;
    uint256 internal constant GENESIS = 1000 * UNIT;
    uint256 internal constant DAILY = 5000 * UNIT;
    bytes32 internal constant SECRET = bytes32(uint256(0x123456));

    address internal alice = address(0xA11CE);
    address internal bob = address(0xB0B);
    FortisNetToken internal hubToken;
    Hub internal hub;
    HubForwarder internal forwarder;
    mapping(uint64 => FortisNetToken) internal tokens;
    mapping(uint64 => Bridge) internal bridges;
    uint256 internal refundWindow = 30 minutes;
    uint256 internal burnWindow = 90 minutes;
    uint256 private _receipts;

    function setUp() public virtual {
        vm.warp(1_800_000_000);
        vm.chainId(HUB);
        hubToken = new FortisNetToken(address(this), GENESIS);
        hub = new Hub(address(this), address(hubToken));
        forwarder = new HubForwarder(hub);
        hubToken.transfer(alice, GENESIS);
        hubToken.appointBridgeMinter(address(hub));
        // Base starts with XFN of its own, Avalanche with none.
        _addChain(BASE, GENESIS);
        _addChain(AVAX, 0);
        vm.chainId(HUB);
    }

    function _addChain(uint64 chainId, uint256 genesis) internal {
        vm.chainId(chainId);
        FortisNetToken token = new FortisNetToken(address(this), genesis);
        if (genesis != 0) token.transfer(alice, genesis);
        token.registerChainAfterDelay(HUB, ChainTypes.EVM);
        Bridge bridge = new Bridge(address(this), address(token), HUB, _bridgeConfig(chainId), bytes32(0), bytes32(0));
        bridge.setCounterpart(_party(address(hub)), _party(address(hubToken)));
        token.appointBridgeMinter(address(bridge));
        (tokens[chainId], bridges[chainId]) = (token, bridge);
        vm.chainId(HUB);
        hubToken.registerChainAfterDelay(chainId, ChainTypes.EVM);
        _open(_routeConfig(chainId, _party(address(bridge)), _party(address(token)), genesis));
    }

    function _open(Hub.RouteConfig memory config) internal returns (bytes32 routeId) {
        hub.proposeRoute(config);
        vm.warp(block.timestamp + 2 days);
        hub.activateRoute(config);
        return hub.routeIdOf(config.chainId, config.bridge);
    }

    function _routeConfig(uint64 chainId, bytes32 bridge, bytes32 token, uint256 supply)
        internal
        pure
        returns (Hub.RouteConfig memory)
    {
        return Hub.RouteConfig(chainId, bridge, token, Hub.ChainLimits(supply, DAILY), _hubConfig(chainId));
    }

    // ---------------------------------------------------------------- validators

    /// @dev Three validators in each group. A chain's keys start at its ID, so no two chains share one.
    function _hubConfig(uint256 seed) internal pure returns (Hub.ValidatorConfig memory c) {
        (c.groupA, c.groupB, c.quorumA, c.quorumB) = (new address[](3), new address[](3), 2, 2);
        for (uint256 i; i < 3; ++i) {
            c.groupA[i] = vm.addr(seed * 100 + 1 + i);
            c.groupB[i] = vm.addr(seed * 100 + 11 + i);
        }
    }

    function _bridgeConfig(uint256 seed) internal pure returns (Bridge.ValidatorConfig memory) {
        return abi.decode(abi.encode(_hubConfig(seed)), (Bridge.ValidatorConfig));
    }

    function _signGroup(bytes32 digest, uint256 first, uint256 second) internal pure returns (bytes[] memory sigs) {
        sigs = new bytes[](2);
        if (vm.addr(first) > vm.addr(second)) (first, second) = (second, first);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(first, digest);
        sigs[0] = abi.encodePacked(r, s, v);
        (v, r, s) = vm.sign(second, digest);
        sigs[1] = abi.encodePacked(r, s, v);
    }

    /// @dev A certificate for the hub by the validators whose keys start at `seed`.
    function _hubCert(uint256 seed, uint256 epoch, bytes32 stage, bytes32 id, bytes32 evidence)
        internal
        view
        returns (Hub.Certificate memory)
    {
        uint64 validUntil = uint64(block.timestamp + 1 hours);
        bytes32 digest = hub.attestationDigest(stage, id, evidence, epoch, validUntil);
        return Hub.Certificate(
            epoch,
            validUntil,
            _signGroup(digest, seed * 100 + 1, seed * 100 + 2),
            _signGroup(digest, seed * 100 + 11, seed * 100 + 12)
        );
    }

    function _bridgeCert(uint64 chainId, bytes32 stage, bytes32 id, bytes32 evidence)
        internal
        view
        returns (Bridge.Certificate memory)
    {
        uint64 validUntil = uint64(block.timestamp + 1 hours);
        bytes32 digest = bridges[chainId].attestationDigest(stage, id, evidence, 1, validUntil);
        uint256 seed = uint256(chainId) * 100;
        return Bridge.Certificate(
            1, validUntil, _signGroup(digest, seed + 1, seed + 2), _signGroup(digest, seed + 11, seed + 12)
        );
    }

    // ---------------------------------------------------------------- transfers

    function _party(address account) internal pure returns (bytes32) {
        return ChainTypes.evmParty(account);
    }

    function _hashlock() internal pure returns (bytes32) {
        return sha256(abi.encodePacked(SECRET));
    }

    /// @dev No two are alike, as on real chains.
    function _receipt() internal returns (Hub.Receipt memory) {
        uint256 n = ++_receipts;
        return Hub.Receipt(keccak256(abi.encode("tx", n)), n, n + 100, keccak256(abi.encode("block", n)));
    }

    function _forBridge(Hub.Receipt memory r) internal pure returns (Bridge.Receipt memory) {
        return abi.decode(abi.encode(r), (Bridge.Receipt));
    }

    function _forBridge(Hub.Transfer memory t) internal pure returns (Bridge.Transfer memory) {
        return abi.decode(abi.encode(t), (Bridge.Transfer));
    }

    function _forHub(Bridge.Transfer memory t) internal pure returns (Hub.Transfer memory) {
        return abi.decode(abi.encode(t), (Hub.Transfer));
    }

    function _lockOnHub(uint64 chainId, uint256 amount) internal returns (bytes32 id) {
        vm.chainId(HUB);
        vm.startPrank(alice);
        hubToken.approve(address(hub), amount);
        id = hub.lockForBridge(
            chainId,
            _party(bob),
            amount,
            0,
            _hashlock(),
            uint64(block.timestamp + refundWindow),
            uint64(block.timestamp + burnWindow)
        );
        vm.stopPrank();
    }

    function _lockOn(uint64 chainId, address from, address recipient, uint256 amount)
        internal
        returns (Hub.Transfer memory)
    {
        vm.chainId(chainId);
        vm.startPrank(from);
        tokens[chainId].approve(address(bridges[chainId]), amount);
        bytes32 id = bridges[chainId].lockForBridge(
            _party(recipient),
            amount,
            amount,
            0,
            _hashlock(),
            uint64(block.timestamp + refundWindow),
            uint64(block.timestamp + burnWindow)
        );
        vm.stopPrank();
        vm.chainId(HUB);
        return _forHub(bridges[chainId].getTransfer(id));
    }

    /// @dev Steps 2 to 5 of a transfer from the hub.
    function _finishFromHub(bytes32 id) internal {
        _registerFromHub(id);
        _processOnHub(id);
        _burnOnHub(id);
        _mintFromHub(id);
    }

    function _registerFromHub(bytes32 id) internal {
        (,, Hub.Transfer memory t) = hub.getDeposit(id);
        uint64 chainId = uint64(t.destinationChainId);
        Bridge bridge = bridges[chainId];
        vm.chainId(chainId);
        Bridge.Receipt memory r = _forBridge(_receipt());
        bridge.registerTransfer(
            _forBridge(t), r, _bridgeCert(chainId, bridge.LOCK_FINALIZED(), id, keccak256(abi.encode(r)))
        );
        vm.chainId(HUB);
    }

    function _processOnHub(bytes32 id) internal {
        (,, Hub.Transfer memory t) = hub.getDeposit(id);
        Hub.Receipt memory r = _receipt();
        bytes32 stage = hub.REGISTRY_FINALIZED();
        hub.markProcessing(id, r, _hubCert(t.destinationChainId, 1, stage, id, keccak256(abi.encode(r))));
    }

    function _burnOnHub(bytes32 id) internal {
        (, bytes32 receiptHash, Hub.Transfer memory t) = hub.getDeposit(id);
        hub.burnTransfer(id, SECRET, _hubCert(t.destinationChainId, 1, hub.AUTHORIZE_BURN(), id, receiptHash));
    }

    function _mintFromHub(bytes32 id) internal {
        (,, Hub.Transfer memory t) = hub.getDeposit(id);
        uint64 chainId = uint64(t.destinationChainId);
        Bridge bridge = bridges[chainId];
        vm.chainId(chainId);
        Bridge.BurnEvidence memory e = Bridge.BurnEvidence(_forBridge(_receipt()), hubToken.totalSupply());
        bridge.mintFromBurn(
            _forBridge(t), e, _bridgeCert(chainId, bridge.BURN_FINALIZED(), id, keccak256(abi.encode(e)))
        );
        vm.chainId(HUB);
    }

    /// @dev Steps 2 to 5 of a transfer to the hub.
    function _finishToHub(Hub.Transfer memory t) internal {
        _registerOnHub(t);
        _burnOn(t);
        _mintOnHub(t);
    }

    function _registerOnHub(Hub.Transfer memory t) internal {
        bytes32 id = hub.computeTransferId(t);
        Hub.Receipt memory r = _receipt();
        hub.registerTransfer(t, r, _hubCert(t.sourceChainId, 1, hub.LOCK_FINALIZED(), id, keccak256(abi.encode(r))));
    }

    function _burnOn(Hub.Transfer memory t) internal {
        uint64 chainId = uint64(t.sourceChainId);
        Bridge bridge = bridges[chainId];
        bytes32 id = hub.computeTransferId(t);
        vm.chainId(chainId);
        Bridge.Receipt memory r = _forBridge(_receipt());
        bytes32 receiptHash = keccak256(abi.encode(r));
        bridge.markProcessing(id, r, _bridgeCert(chainId, bridge.REGISTRY_FINALIZED(), id, receiptHash));
        bridge.burnTransfer(id, SECRET, _bridgeCert(chainId, bridge.AUTHORIZE_BURN(), id, receiptHash));
        vm.chainId(HUB);
    }

    function _mintOnHub(Hub.Transfer memory t) internal {
        (Hub.BurnEvidence memory e, Hub.Certificate memory c) = _mintArguments(t, t.sourceChainId, 1);
        hub.mintFromBurn(t, e, c);
    }

    function _mintArguments(Hub.Transfer memory t, uint256 seed, uint256 epoch)
        internal
        returns (Hub.BurnEvidence memory e, Hub.Certificate memory c)
    {
        e = Hub.BurnEvidence(_receipt(), 0);
        c = _hubCert(seed, epoch, hub.BURN_FINALIZED(), hub.computeTransferId(t), keccak256(abi.encode(e)));
    }

    function _status(bytes32 id) internal view returns (Hub.DepositStatus status) {
        (status,,) = hub.getDeposit(id);
    }
}
