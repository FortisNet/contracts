// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Test} from "forge-std/Test.sol";
import {ChainTypes} from "../../src/ChainTypes.sol";
import {FortisNetToken} from "../../src/FortisNetToken.sol";
import {InterledgerHub as Hub} from "../../src/InterledgerHub.sol";
import {TokenConfig} from "./TokenConfig.sol";

using TokenConfig for FortisNetToken;

/// @dev Three chains, each with the unmodified token and a hub of its own, and a direct route between every two.
///      Each end of a route has its own validators.
abstract contract HubMesh is Test {
    uint256 internal constant UNIT = 1e6;
    uint256 internal constant GENESIS = 1000 * UNIT;
    uint256 internal constant CREDIT = 100 * UNIT;
    uint256 internal constant DAILY = 5000 * UNIT;
    uint64 internal constant ETH = 1;
    uint64 internal constant BASE = 8453;
    uint64 internal constant AVAX = 43114;
    bytes32 internal constant SECRET = bytes32(uint256(0x123456));

    address internal alice = address(0xA11CE);
    uint64[3] internal all = [ETH, BASE, AVAX];
    mapping(uint64 => FortisNetToken) internal tokens;
    mapping(uint64 => Hub) internal hubs;
    uint256 private _receipts;

    function setUp() public virtual {
        vm.warp(1_800_000_000);
        for (uint256 i; i < 3; ++i) {
            vm.chainId(all[i]);
            FortisNetToken token = new FortisNetToken(address(this), GENESIS);
            token.transfer(alice, GENESIS);
            (tokens[all[i]], hubs[all[i]]) = (token, new Hub(address(this), address(token)));
            token.appointBridgeMinter(address(hubs[all[i]]));
        }
        for (uint256 i; i < 3; ++i) {
            for (uint256 j; j < 3; ++j) {
                if (i != j) _connect(all[i], all[j]);
            }
        }
    }

    /// @dev One direction of a route: what `here` accepts from `there`.
    function _connect(uint64 here, uint64 there) private {
        vm.chainId(here);
        tokens[here].registerChainAfterDelay(there, ChainTypes.EVM);
        Hub.RouteConfig memory config = Hub.RouteConfig(
            there,
            _party(address(hubs[there])),
            _party(address(tokens[there])),
            Hub.ChainLimits(CREDIT, DAILY),
            _validators(here, there)
        );
        hubs[here].proposeRoute(config);
        vm.warp(block.timestamp + 2 days);
        hubs[here].activateRoute(config);
    }

    function _party(address account) internal pure returns (bytes32) {
        return ChainTypes.evmParty(account);
    }

    /// @dev The first key of the validators that the hub on `here` has for its route to `there`.
    function _keys(uint256 here, uint256 there) private pure returns (uint256) {
        return (here * 100_000 + there) * 100;
    }

    function _validators(uint64 here, uint64 there) private pure returns (Hub.ValidatorConfig memory c) {
        (c.groupA, c.groupB, c.quorumA, c.quorumB) = (new address[](2), new address[](2), 2, 2);
        uint256 first = _keys(here, there);
        for (uint256 i; i < 2; ++i) {
            (c.groupA[i], c.groupB[i]) = (vm.addr(first + 1 + i), vm.addr(first + 11 + i));
        }
    }

    function _sign(bytes32 digest, uint256 first) private pure returns (bytes[] memory signatures) {
        uint256 second = first + 1;
        if (vm.addr(first) > vm.addr(second)) (first, second) = (second, first);
        signatures = new bytes[](2);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(first, digest);
        signatures[0] = abi.encodePacked(r, s, v);
        (v, r, s) = vm.sign(second, digest);
        signatures[1] = abi.encodePacked(r, s, v);
    }

    /// @dev Signed for the hub on `here`, by its validators for the route to `there`.
    function _certificate(uint64 here, uint64 there, bytes32 stage, bytes32 id, bytes32 evidence)
        internal
        view
        returns (Hub.Certificate memory)
    {
        uint64 validUntil = uint64(block.timestamp + 1 hours);
        bytes32 digest = hubs[here].attestationDigest(stage, id, evidence, 1, validUntil);
        uint256 first = _keys(here, there);
        return Hub.Certificate(1, validUntil, _sign(digest, first + 1), _sign(digest, first + 11));
    }

    function _receipt() internal returns (Hub.Receipt memory) {
        uint256 n = ++_receipts;
        return Hub.Receipt(keccak256(abi.encode("tx", n)), n, n + 100, keccak256(abi.encode("block", n)));
    }

    function _lock(uint64 from, uint64 to, uint256 amount) internal returns (Hub.Transfer memory t) {
        vm.chainId(from);
        Hub hub = hubs[from];
        vm.startPrank(alice);
        tokens[from].approve(address(hub), amount);
        bytes32 id = hub.lockForBridge(
            to,
            _party(alice),
            amount,
            amount,
            sha256(abi.encodePacked(SECRET)),
            uint64(block.timestamp + 30 minutes),
            uint64(block.timestamp + 90 minutes)
        );
        vm.stopPrank();
        (,, t) = hub.getDeposit(id);
    }

    function _ends(Hub.Transfer memory t) internal view returns (uint64 from, uint64 to, bytes32 id) {
        (from, to) = (uint64(t.sourceChainId), uint64(t.destinationChainId));
        id = hubs[from].computeTransferId(t);
    }

    function _register(Hub.Transfer memory t) internal {
        (uint64 from, uint64 to, bytes32 id) = _ends(t);
        vm.chainId(to);
        Hub.Receipt memory r = _receipt();
        bytes32 stage = hubs[to].LOCK_FINALIZED();
        hubs[to].registerTransfer(t, r, _certificate(to, from, stage, id, keccak256(abi.encode(r))));
    }

    function _process(Hub.Transfer memory t) internal {
        (uint64 from, uint64 to, bytes32 id) = _ends(t);
        vm.chainId(from);
        Hub.Receipt memory r = _receipt();
        bytes32 stage = hubs[from].REGISTRY_FINALIZED();
        hubs[from].markProcessing(id, r, _certificate(from, to, stage, id, keccak256(abi.encode(r))));
    }

    function _burn(Hub.Transfer memory t) internal {
        (uint64 from, uint64 to, bytes32 id) = _ends(t);
        vm.chainId(from);
        (, bytes32 receiptHash,) = hubs[from].getDeposit(id);
        bytes32 stage = hubs[from].AUTHORIZE_BURN();
        hubs[from].burnTransfer(id, SECRET, _certificate(from, to, stage, id, receiptHash));
    }

    function _mint(Hub.Transfer memory t) internal {
        (uint64 from, uint64 to, bytes32 id) = _ends(t);
        vm.chainId(to);
        Hub.BurnEvidence memory e = Hub.BurnEvidence(_receipt(), tokens[from].totalSupply());
        bytes32 stage = hubs[to].BURN_FINALIZED();
        hubs[to].mintFromBurn(t, e, _certificate(to, from, stage, id, keccak256(abi.encode(e))));
    }

    function _send(uint64 from, uint64 to, uint256 amount) internal {
        Hub.Transfer memory t = _lock(from, to, amount);
        _register(t);
        _process(t);
        _burn(t);
        _mint(t);
    }

    /// @dev What `here` still accepts from `there`.
    function _credit(uint64 here, uint64 there) internal view returns (uint256) {
        return hubs[here].getChain(there).supply;
    }
}
