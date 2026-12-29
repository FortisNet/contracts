// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {HubForwarder, ForwardingAccount} from "../src/HubForwarder.sol";
import {InterledgerHub as Hub} from "../src/InterledgerHub.sol";
import {HubTestFixture} from "./helpers/HubTestFixture.sol";

contract HubForwarderTest is HubTestFixture {
    address private owner = address(0x0E12);
    address private relayer = address(0x4E1A);

    function _order() private view returns (HubForwarder.Order memory) {
        return HubForwarder.Order({
            destinationChainId: AVAX,
            recipient: _party(bob),
            minimumAmount: 90 * UNIT,
            minimumRecipientAmount: 80 * UNIT,
            hashlock: _hashlock(),
            refundWindow: 1 hours,
            burnWindow: 2 hours,
            owner: owner,
            salt: "one"
        });
    }

    /// @dev Base to Avalanche with one secret and no transaction by the sender on the hub's chain.
    function testAChainReachesAnyOtherThroughTheHub() public {
        HubForwarder.Order memory order = _order();
        address account = forwarder.addressOf(order);
        assertEq(account.code.length, 0);
        _finishToHub(_lockOn(BASE, alice, account, 100 * UNIT));
        assertEq(hubToken.balanceOf(account), 100 * UNIT);

        vm.prank(relayer);
        bytes32 id = forwarder.forward(order);
        (,, Hub.Transfer memory t) = hub.getDeposit(id);
        assertEq(t.recipient, _party(bob));
        assertEq(t.depositor, _party(account));
        assertEq(t.amount, 100 * UNIT);
        assertEq(t.minimumRecipientAmount, 80 * UNIT);
        assertEq(t.refundAfter, block.timestamp + 1 hours);
        assertEq(t.burnBefore, block.timestamp + 2 hours);
        assertEq(forwarder.forwarded(forwarder.orderIdOf(order)), id);
        _finishFromHub(id);
        assertEq(tokens[AVAX].balanceOf(bob), 100 * UNIT);
        assertEq(hub.getChain(BASE).supply, GENESIS - 100 * UNIT);
        assertEq(hub.getChain(AVAX).supply, 100 * UNIT);
        assertEq(hubToken.totalSupply(), GENESIS);
    }

    function testAnotherOrderIsAnotherAddress() public {
        address account = forwarder.addressOf(_order());
        for (uint256 i; i < 9; ++i) {
            HubForwarder.Order memory o = _order();
            if (i == 0) o.destinationChainId = BASE;
            else if (i == 1) o.recipient = _party(relayer);
            else if (i == 2) o.minimumAmount += 1;
            else if (i == 3) o.minimumRecipientAmount += 1;
            else if (i == 4) o.hashlock = "other";
            else if (i == 5) o.refundWindow += 1;
            else if (i == 6) o.burnWindow += 1;
            else if (i == 7) o.owner = relayer;
            else o.salt = "two";
            assertNotEq(forwarder.addressOf(o), account);
        }
        // So a relayer with a changed order finds nothing to send.
        vm.prank(alice);
        hubToken.transfer(account, 100 * UNIT);
        HubForwarder.Order memory stolen = _order();
        stolen.recipient = _party(relayer);
        vm.expectRevert(abi.encodeWithSelector(HubForwarder.BelowMinimum.selector, 0, 90 * UNIT));
        forwarder.forward(stolen);
        assertNotEq(new HubForwarder(hub).addressOf(_order()), account);
    }

    function testAReturnedTransferGoesToTheOwner() public {
        HubForwarder.Order memory order = _order();
        address account = forwarder.addressOf(order);
        vm.prank(alice);
        hubToken.transfer(account, 100 * UNIT);
        vm.prank(relayer);
        vm.expectRevert(HubForwarder.OnlyOwner.selector);
        forwarder.release(order);

        vm.prank(relayer);
        bytes32 id = forwarder.forward(order);
        vm.warp(block.timestamp + 1 hours);
        hub.refundDeposit(id);
        assertEq(hubToken.balanceOf(account), 100 * UNIT);
        // Nobody but the owner can lock it up again, and anyone can hand it to the owner.
        vm.startPrank(relayer);
        vm.expectRevert(abi.encodeWithSelector(HubForwarder.AlreadyForwarded.selector, id));
        forwarder.forward(order);
        forwarder.release(order);
        vm.expectRevert(HubForwarder.NothingToRelease.selector);
        forwarder.release(order);
        vm.stopPrank();
        assertEq(hubToken.balanceOf(owner), 100 * UNIT);
    }

    function testTheOwnerCanTryAgain() public {
        HubForwarder.Order memory order = _order();
        address account = forwarder.addressOf(order);
        vm.prank(alice);
        hubToken.transfer(account, 100 * UNIT);
        bytes32 first = forwarder.forward(order);
        vm.warp(block.timestamp + 1 hours);
        hub.refundDeposit(first);
        vm.prank(owner);
        bytes32 second = forwarder.forward(order);
        assertNotEq(first, second);
        _finishFromHub(second);
        assertEq(tokens[AVAX].balanceOf(bob), 100 * UNIT);
    }

    function testTheOwnerCanTakeItWhenTheRouteIsClosed() public {
        HubForwarder.Order memory order = _order();
        vm.startPrank(alice);
        hubToken.transfer(forwarder.addressOf(order), 100 * UNIT);
        vm.stopPrank();
        bytes32 routeId = hub.routeIdOf(AVAX, _party(address(bridges[AVAX])));
        hub.pauseRoute(routeId);
        vm.expectRevert(abi.encodeWithSelector(Hub.RoutePaused.selector, routeId));
        forwarder.forward(order);
        vm.prank(owner);
        forwarder.release(order);
        assertEq(hubToken.balanceOf(owner), 100 * UNIT);
    }

    function testASmallAmountCannotUseUpTheOrder() public {
        HubForwarder.Order memory order = _order();
        address account = forwarder.addressOf(order);
        vm.prank(alice);
        hubToken.transfer(account, 1);
        vm.expectRevert(abi.encodeWithSelector(HubForwarder.BelowMinimum.selector, 1, 90 * UNIT));
        forwarder.forward(order);
        vm.prank(alice);
        hubToken.transfer(account, 100 * UNIT);
        forwarder.forward(order);
        assertEq(hub.totalLocked(), 100 * UNIT + 1);
    }

    function testRefusesOrdersThatCannotWork() public {
        for (uint256 i; i < 9; ++i) {
            HubForwarder.Order memory o = _order();
            if (i == 0) o.owner = address(0);
            else if (i == 1) o.owner = address(hub);
            else if (i == 2) o.owner = address(hubToken);
            else if (i == 3) o.refundWindow = 0;
            else if (i == 4) o.burnWindow = o.refundWindow;
            else if (i == 5) o.burnWindow = 30 days + 1;
            else if (i == 6) o.hashlock = 0;
            else if (i == 7) o.minimumRecipientAmount = o.minimumAmount + 1;
            else (o.minimumAmount, o.minimumRecipientAmount) = (0, 0);
            vm.expectRevert(HubForwarder.InvalidOrder.selector);
            forwarder.checkOrder(o);
        }
    }

    function testOnlyTheForwarderCommandsAnAccount() public {
        HubForwarder.Order memory order = _order();
        address account = forwarder.addressOf(order);
        vm.prank(alice);
        hubToken.transfer(account, 100 * UNIT);
        forwarder.forward(order);
        vm.startPrank(owner);
        vm.expectRevert();
        ForwardingAccount(account).release(owner, 1);
        vm.expectRevert();
        ForwardingAccount(account).lock(order, 1);
    }
}
