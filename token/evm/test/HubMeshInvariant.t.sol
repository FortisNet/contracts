// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {StdInvariant} from "forge-std/StdInvariant.sol";
import {Test} from "forge-std/Test.sol";
import {InterledgerHub as Hub} from "../src/InterledgerHub.sol";
import {HubMesh} from "./helpers/HubMesh.sol";

/// @dev Honest validators, and random transfers between any two of three hubs that stop, continue or expire at random.
contract MeshHandler is HubMesh {
    enum Step {
        Locked,
        Registered,
        Processing,
        Burned,
        Done
    }

    struct Item {
        Hub.Transfer transfer;
        Step step;
    }

    Item[] private _items;
    /// @dev Burned and not minted yet, by source and destination.
    mapping(uint64 => mapping(uint64 => uint256)) private _inTransit;
    /// @dev Credit that governance gave a pair of chains, on both ends together.
    mapping(uint64 => mapping(uint64 => uint256)) private _given;
    uint256 private _allInTransit;
    uint256 public minted;

    constructor() {
        setUp();
        for (uint256 i; i < 3; ++i) {
            for (uint256 j; j < 3; ++j) {
                if (i != j) _given[all[i]][all[j]] = CREDIT;
            }
        }
    }

    function _pair(uint256 seed) private view returns (uint64 a, uint64 b) {
        a = all[seed % 3];
        b = all[(seed % 3 + 1 + (seed / 3) % 2) % 3];
    }

    /// @dev Takes some of the transfer's steps at once, and leaves the others to `advance`.
    function send(uint8 seed, uint96 amount, uint8 steps) external {
        (uint64 from, uint64 to) = _pair(seed);
        uint256 most = tokens[from].balanceOf(alice);
        if (most > 2 * CREDIT) most = 2 * CREDIT;
        if (most == 0) return;
        _items.push(Item(_lock(from, to, bound(amount, 1, most)), Step.Locked));
        for (uint256 i = steps % 5; i != 0; --i) {
            _advance(_items[_items.length - 1]);
        }
    }

    function advance(uint256 index) external {
        if (_items.length != 0) _advance(_items[index % _items.length]);
    }

    function _advance(Item storage item) private {
        Hub.Transfer memory t = item.transfer;
        (uint64 from, uint64 to, bytes32 id) = _ends(t);
        if (item.step == Step.Locked) {
            if (block.timestamp >= t.refundAfter) return _refund(item, from, id);
            if (t.amount > _credit(to, from)) return;
            _register(t);
            item.step = Step.Registered;
        } else if (item.step == Step.Registered) {
            if (block.timestamp >= t.refundAfter) return _refund(item, from, id);
            _process(t);
            item.step = Step.Processing;
        } else if (item.step == Step.Processing) {
            if (block.timestamp >= t.burnBefore) {
                vm.chainId(from);
                hubs[from].cancelProcessing(id);
                item.step = Step.Done;
                return;
            }
            _burn(t);
            item.step = Step.Burned;
            _inTransit[from][to] += t.amount;
            _allInTransit += t.amount;
        } else if (item.step == Step.Burned) {
            if (t.amount > _credit(to, from) || t.amount > hubs[to].availableToday(from)) return;
            _mint(t);
            item.step = Step.Done;
            _inTransit[from][to] -= t.amount;
            _allInTransit -= t.amount;
            ++minted;
        }
    }

    function _refund(Item storage item, uint64 from, bytes32 id) private {
        vm.chainId(from);
        hubs[from].refundDeposit(id);
        item.step = Step.Done;
    }

    function lower(uint8 seed, uint96 amount) external {
        (uint64 here, uint64 there) = _pair(seed);
        uint256 credit = _credit(here, there);
        if (credit == 0) return;
        amount = uint96(bound(amount, 1, credit));
        vm.chainId(here);
        hubs[here].lowerSupply(there, amount);
        // The amount can include credit that the other end's transfers earned, so this may go below zero.
        unchecked {
            _given[here][there] -= amount;
        }
    }

    /// @dev Takes two days, in which transfers expire, so it happens rarely.
    function raise(uint8 seed, uint96 amount) external {
        if (seed % 8 != 0) return;
        seed /= 8;
        (uint64 here, uint64 there) = _pair(seed);
        Hub.ChainLimits memory more = Hub.ChainLimits(bound(amount, 1, CREDIT), DAILY);
        vm.chainId(here);
        hubs[here].proposeLimits(there, more);
        vm.warp(block.timestamp + 2 days);
        hubs[here].activateLimits(there, more);
        unchecked {
            _given[here][there] += more.addedSupply;
        }
    }

    function wait_(uint32 time) external {
        vm.warp(block.timestamp + bound(time, 0, 20 minutes));
    }

    function check() external view {
        uint256 total = _allInTransit;
        for (uint256 i; i < 3; ++i) {
            (uint64 a, uint64 b, uint64 c) = (all[i], all[(i + 1) % 3], all[(i + 2) % 3]);
            total += tokens[a].totalSupply();
            assertEq(hubs[a].remoteSupply(), _credit(a, b) + _credit(a, c));
            assertEq(tokens[a].balanceOf(address(hubs[a])), hubs[a].totalLocked());
            unchecked {
                assertEq(
                    _credit(a, b) + _credit(b, a),
                    _given[a][b] + _given[b][a] + _inTransit[a][b] + _inTransit[b][a],
                    "transfers move credit between the two ends and create none"
                );
            }
        }
        assertEq(total, 3 * GENESIS, "no XFN appears or disappears");
    }
}

/// forge-config: default.invariant.runs = 48
/// forge-config: default.invariant.depth = 200
contract HubMeshInvariantTest is StdInvariant, Test {
    MeshHandler private _handler;

    function setUp() public {
        _handler = new MeshHandler();
        bytes4[] memory selectors = new bytes4[](9);
        (selectors[0], selectors[1]) = (MeshHandler.send.selector, MeshHandler.send.selector);
        // Most steps are this one, so that transfers finish.
        for (uint256 i = 2; i < 6; ++i) {
            selectors[i] = MeshHandler.advance.selector;
        }
        selectors[6] = MeshHandler.lower.selector;
        selectors[7] = MeshHandler.raise.selector;
        selectors[8] = MeshHandler.wait_.selector;
        targetContract(address(_handler));
        targetSelector(FuzzSelector(address(_handler), selectors));
    }

    /// @dev Without finished transfers the invariant would say little.
    function afterInvariant() public view {
        assertGt(_handler.minted(), 0);
    }

    function invariantCreditAndSupplyAreConserved() public view {
        _handler.check();
    }
}
