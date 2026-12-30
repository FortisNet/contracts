// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {InterledgerHub as Hub} from "../src/InterledgerHub.sol";
import {HubMesh} from "./helpers/HubMesh.sol";

/// @dev Hubs that are connected directly to each other, without a hub in the middle.
contract HubToHubTest is HubMesh {
    function testEveryChainSendsToEveryOther() public {
        for (uint256 i; i < 3; ++i) {
            for (uint256 j; j < 3; ++j) {
                if (i != j) _send(all[i], all[j], 40 * UNIT);
            }
        }
        for (uint256 i; i < 3; ++i) {
            assertEq(tokens[all[i]].balanceOf(alice), GENESIS, "as much arrived as left");
            assertEq(hubs[all[i]].totalLocked(), 0);
            assertEq(hubs[all[i]].remoteSupply(), 2 * CREDIT);
        }
    }

    function testCreditFollowsWhatIsSent() public {
        _send(ETH, BASE, 60 * UNIT);
        assertEq(_credit(ETH, BASE), CREDIT + 60 * UNIT, "that much more may come back");
        assertEq(_credit(BASE, ETH), CREDIT - 60 * UNIT);
        assertEq(_credit(ETH, AVAX), CREDIT, "other routes are not touched");
        _send(BASE, ETH, 160 * UNIT);
        assertEq(_credit(ETH, BASE), 0);
        assertEq(_credit(BASE, ETH), 2 * CREDIT);
    }

    /// @dev Traffic in a circle uses credit up although everybody is honest. Nobody loses anything, and governance moves
    ///      the credit back.
    function testACircleUsesUpCreditUntilGovernanceMovesIt() public {
        _send(ETH, BASE, CREDIT);
        _send(BASE, AVAX, CREDIT);
        _send(AVAX, ETH, CREDIT);
        assertEq(_credit(BASE, ETH), 0);
        assertEq(_credit(ETH, BASE), 2 * CREDIT);

        Hub.Transfer memory t = _lock(ETH, BASE, UNIT);
        (,, bytes32 id) = _ends(t);
        Hub.Receipt memory r = _receipt();
        vm.chainId(BASE);
        Hub.Certificate memory c = _certificate(BASE, ETH, hubs[BASE].LOCK_FINALIZED(), id, keccak256(abi.encode(r)));
        vm.expectRevert(abi.encodeWithSelector(Hub.SupplyExceeded.selector, ETH, UNIT, 0));
        hubs[BASE].registerTransfer(t, r, c);
        // It was refused before the burn, so the sender gets everything back.
        vm.warp(t.refundAfter);
        vm.chainId(ETH);
        hubs[ETH].refundDeposit(id);
        assertEq(tokens[ETH].balanceOf(alice), GENESIS);

        hubs[ETH].lowerSupply(BASE, uint128(CREDIT));
        Hub.ChainLimits memory more = Hub.ChainLimits(CREDIT, DAILY);
        vm.chainId(BASE);
        hubs[BASE].proposeLimits(ETH, more);
        vm.warp(block.timestamp + 2 days);
        hubs[BASE].activateLimits(ETH, more);
        assertEq(_credit(ETH, BASE), CREDIT);
        assertEq(_credit(BASE, ETH), CREDIT);
        _send(ETH, BASE, CREDIT);
    }

    /// @dev Every validator of every route from Avalanche lies. Each other chain loses at most the credit it gave.
    function testACompromisedChainTakesAtMostTheCreditOfEachRoute() public {
        for (uint256 i; i < 2; ++i) {
            uint64 victim = all[i];
            Hub.Transfer memory forged = _forged(victim, CREDIT, 1);
            _register(forged);
            _mint(forged);
            Hub.Transfer memory again = _forged(victim, 1, 2);
            (,, bytes32 id) = _ends(again);
            Hub.Receipt memory r = _receipt();
            Hub.Certificate memory c =
                _certificate(victim, AVAX, hubs[victim].LOCK_FINALIZED(), id, keccak256(abi.encode(r)));
            vm.expectRevert(abi.encodeWithSelector(Hub.SupplyExceeded.selector, AVAX, 1, 0));
            hubs[victim].registerTransfer(again, r, c);
            assertEq(tokens[victim].totalSupply(), GENESIS + CREDIT);
        }
        // The route between the other two still works.
        _send(ETH, BASE, 50 * UNIT);
    }

    function testRefundsBetweenHubs() public {
        Hub.Transfer memory t = _lock(BASE, AVAX, 70 * UNIT);
        (,, bytes32 id) = _ends(t);
        _register(t);
        _process(t);
        vm.warp(t.burnBefore);
        vm.chainId(BASE);
        hubs[BASE].cancelProcessing(id);
        vm.chainId(AVAX);
        Hub.Receipt memory r = _receipt();
        bytes32 stage = hubs[AVAX].REFUND_FINALIZED();
        hubs[AVAX].cancelRegistration(t, r, _certificate(AVAX, BASE, stage, id, keccak256(abi.encode(r))));
        assertEq(uint256(hubs[AVAX].registries(id)), uint256(Hub.RegistryStatus.Cancelled));
        assertEq(tokens[BASE].balanceOf(alice), GENESIS);
        assertEq(_credit(AVAX, BASE), CREDIT, "nothing arrived, so no credit is used");
    }

    /// @dev Both ends of a route have validators. Those of one end can sign nothing for the other.
    function testACertificateCountsOnOneHubOnly() public {
        Hub.Transfer memory t = _lock(ETH, BASE, UNIT);
        (,, bytes32 id) = _ends(t);
        Hub.Receipt memory r = _receipt();
        Hub.Certificate memory c = _certificate(ETH, BASE, hubs[ETH].LOCK_FINALIZED(), id, keccak256(abi.encode(r)));
        vm.chainId(BASE);
        vm.expectRevert(Hub.InvalidSignature.selector);
        hubs[BASE].registerTransfer(t, r, c);
    }

    function _forged(uint64 victim, uint256 amount, uint256 number) private view returns (Hub.Transfer memory) {
        return Hub.Transfer({
            sourceChainId: AVAX,
            sourceBridge: _party(address(hubs[AVAX])),
            sourceToken: _party(address(tokens[AVAX])),
            destinationChainId: victim,
            destinationBridge: _party(address(hubs[victim])),
            destinationToken: _party(address(tokens[victim])),
            nonce: number,
            depositor: _party(alice),
            recipient: _party(address(0xBAD)),
            amount: amount,
            minimumRecipientAmount: 0,
            hashlock: bytes32(uint256(1)),
            refundAfter: uint64(block.timestamp + 1 hours),
            burnBefore: uint64(block.timestamp + 2 hours)
        });
    }
}
