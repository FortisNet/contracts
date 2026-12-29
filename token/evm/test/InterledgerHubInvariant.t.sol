// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {StdInvariant} from "forge-std/StdInvariant.sol";
import {Test} from "forge-std/Test.sol";
import {HubForwarder} from "../src/HubForwarder.sol";
import {InterledgerBridge as Bridge} from "../src/InterledgerBridge.sol";
import {InterledgerHub as Hub} from "../src/InterledgerHub.sol";
import {HubTestFixture} from "./helpers/HubTestFixture.sol";

/// @dev Three chains with honest validators, and random transfers that stop, continue or expire at random.
contract HubHandler is HubTestFixture {
    struct Item {
        Hub.Transfer transfer;
        bool burned;
        bool minted;
    }

    Item[] private _items;
    uint256 private _inTransit;
    uint256 private _salt;
    uint256 public minted;

    constructor() {
        setUp();
    }

    function _chain(uint256 seed) private pure returns (uint64) {
        return seed % 2 == 0 ? BASE : AVAX;
    }

    function send(uint256 seed, uint96 amount) external {
        uint256 balance = hubToken.balanceOf(alice);
        if (balance == 0) return;
        bytes32 id = _lockOnHub(_chain(seed), bound(amount, 1, balance));
        _track(id);
    }

    function _track(bytes32 id) private {
        (,, Hub.Transfer memory t) = hub.getDeposit(id);
        _items.push(Item(t, false, false));
    }

    function bringBack(uint256 seed, uint96 amount) external {
        uint64 chainId = _chain(seed);
        address from = tokens[chainId].balanceOf(alice) != 0 ? alice : bob;
        uint256 balance = tokens[chainId].balanceOf(from);
        if (balance == 0) return;
        _items.push(Item(_lockOn(chainId, from, alice, bound(amount, 1, balance)), false, false));
    }

    /// @dev Across the hub: the XFN lands on an order's address and goes on from there.
    function forward(uint256 seed, uint96 amount) external {
        uint256 balance = hubToken.balanceOf(alice);
        if (balance == 0) return;
        HubForwarder.Order memory order = HubForwarder.Order(
            _chain(seed), _party(bob), 1, 0, _hashlock(), 30 minutes, 90 minutes, alice, bytes32(++_salt)
        );
        vm.startPrank(alice);
        hubToken.transfer(forwarder.addressOf(order), bound(amount, 1, balance));
        vm.stopPrank();
        _track(forwarder.forward(order));
    }

    function advance(uint256 index) external {
        if (_items.length == 0) return;
        Item storage item = _items[index % _items.length];
        Hub.Transfer memory t = item.transfer;
        bytes32 id = hub.computeTransferId(t);
        if (item.minted) return;
        if (t.sourceChainId == HUB) {
            Hub.DepositStatus status = _status(id);
            if (status == Hub.DepositStatus.Locked && block.timestamp < t.refundAfter) {
                if (uint256(bridges[uint64(t.destinationChainId)].getRegistry(id).status) == 0) _registerFromHub(id);
                else _processOnHub(id);
            } else if (status == Hub.DepositStatus.Processing && block.timestamp < t.burnBefore) {
                _burnOnHub(id);
                item.burned = true;
                _inTransit += t.amount;
            } else if (status == Hub.DepositStatus.Burned) {
                _mintFromHub(id);
                _finish(item);
            }
        } else if (hub.registries(id) == Hub.RegistryStatus.None) {
            if (block.timestamp < t.refundAfter) _registerOnHub(t);
        } else if (!item.burned) {
            (Bridge.DepositStatus status,) = bridges[uint64(t.sourceChainId)].deposits(id);
            if (status == Bridge.DepositStatus.Locked && block.timestamp < t.refundAfter) {
                _burnOn(t);
                item.burned = true;
                _inTransit += t.amount;
            }
        } else if (t.amount <= hub.availableToday(uint64(t.sourceChainId))) {
            _mintOnHub(t);
            _finish(item);
        }
    }

    function _finish(Item storage item) private {
        item.minted = true;
        _inTransit -= item.transfer.amount;
        ++minted;
    }

    function refund(uint256 index) external {
        if (_items.length == 0) return;
        Hub.Transfer memory t = _items[index % _items.length].transfer;
        if (t.sourceChainId != HUB) return;
        bytes32 id = hub.computeTransferId(t);
        Hub.DepositStatus status = _status(id);
        if (status == Hub.DepositStatus.Locked && block.timestamp >= t.refundAfter) hub.refundDeposit(id);
        if (status == Hub.DepositStatus.Processing && block.timestamp >= t.burnBefore) hub.cancelProcessing(id);
    }

    function wait_(uint32 time) external {
        vm.warp(block.timestamp + bound(time, 0, 20 minutes));
    }

    function check() external view {
        (uint256 base, uint256 avax) = (tokens[BASE].totalSupply(), tokens[AVAX].totalSupply());
        assertEq(hubToken.totalSupply() + base + avax + _inTransit, 2 * GENESIS, "no XFN appears or disappears");
        assertEq(hubToken.totalSupply() + hub.remoteSupply(), 2 * GENESIS, "the hub knows the total by itself");
        assertGe(hub.getChain(BASE).supply, base, "a chain never has more than the hub counts");
        assertGe(hub.getChain(AVAX).supply, avax, "a chain never has more than the hub counts");
        assertEq(hub.getChain(BASE).supply + hub.getChain(AVAX).supply, hub.remoteSupply());
        uint256 locked;
        for (uint256 i; i < _items.length; ++i) {
            if (_items[i].transfer.sourceChainId != HUB) continue;
            Hub.DepositStatus status = _status(hub.computeTransferId(_items[i].transfer));
            if (status == Hub.DepositStatus.Locked || status == Hub.DepositStatus.Processing) {
                locked += _items[i].transfer.amount;
            }
        }
        assertEq(hub.totalLocked(), locked);
        assertEq(hubToken.balanceOf(address(hub)), locked);
    }
}

/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 200
contract InterledgerHubInvariantTest is StdInvariant, Test {
    HubHandler private _handler;

    function setUp() public {
        _handler = new HubHandler();
        bytes4[] memory selectors = new bytes4[](8);
        selectors[0] = HubHandler.send.selector;
        selectors[1] = HubHandler.bringBack.selector;
        selectors[2] = HubHandler.forward.selector;
        selectors[3] = HubHandler.advance.selector;
        // Most steps are this one, so that transfers finish.
        (selectors[4], selectors[5]) = (selectors[3], selectors[3]);
        selectors[6] = HubHandler.refund.selector;
        selectors[7] = HubHandler.wait_.selector;
        targetContract(address(_handler));
        targetSelector(FuzzSelector(address(_handler), selectors));
    }

    function invariantSupplyIsConserved() public view {
        _handler.check();
    }
}
