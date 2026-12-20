// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {FortisNetToken} from "../src/FortisNetToken.sol";
import {XfnSale} from "../src/XfnSale.sol";

contract RejectingTreasury {
    receive() external payable {
        revert("no thanks");
    }
}

contract XfnSaleTest is Test {
    uint256 internal constant UNIT = 1e6; // XFN has 6 decimals
    uint256 internal constant PER_BNB = 100_000 * UNIT; // 0.1 BNB -> 10,000 XFN

    FortisNetToken internal token;
    XfnSale internal sale;
    address internal owner = makeAddr("owner");
    address payable internal treasury = payable(makeAddr("treasury"));
    address internal buyer = makeAddr("buyer");

    function setUp() public {
        token = new FortisNetToken(address(this), 1_000_000 * UNIT);
        sale = new XfnSale(token, PER_BNB, treasury, owner);
        token.transfer(address(sale), 500_000 * UNIT);
        vm.deal(buyer, 10 ether);
    }

    function test_packagesBuyTheAdvertisedAmounts() public view {
        assertEq(sale.quote(0.1 ether), 10_000 * UNIT);
        assertEq(sale.quote(0.2 ether), 20_000 * UNIT);
        assertEq(sale.quote(0.3 ether), 30_000 * UNIT);
    }

    function test_buyPaysTreasuryAndDeliversXfnAtomically() public {
        vm.expectEmit(address(sale));
        emit XfnSale.Purchased(buyer, 0.1 ether, 10_000 * UNIT);
        vm.prank(buyer);
        uint256 received = sale.buy{value: 0.1 ether}(10_000 * UNIT);

        assertEq(received, 10_000 * UNIT);
        assertEq(token.balanceOf(buyer), 10_000 * UNIT);
        assertEq(treasury.balance, 0.1 ether);
        assertEq(address(sale).balance, 0);
        assertEq(sale.totalSold(), 10_000 * UNIT);
        assertEq(sale.available(), 490_000 * UNIT);
    }

    function test_cannotSellMoreThanDeposited() public {
        vm.deal(buyer, 100 ether);
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(XfnSale.SoldOut.selector, 600_000 * UNIT, 500_000 * UNIT));
        sale.buy{value: 6 ether}(0);
    }

    function test_dustPaymentBuysNothingAndReverts() public {
        vm.prank(buyer);
        vm.expectRevert(XfnSale.NothingToBuy.selector);
        sale.buy{value: 1}(0);
    }

    function test_transferFeeSwitchedOnAfterReviewRevertsTheBuy() public {
        token.setTreasury(makeAddr("feeTreasury"));
        token.setTransferFee(100); // 1%

        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(XfnSale.ReceivedTooLittle.selector, 9_900 * UNIT, 10_000 * UNIT));
        sale.buy{value: 0.1 ether}(10_000 * UNIT);

        // A buyer who accepts the fee gets what actually arrives, and that is what is recorded.
        vm.prank(buyer);
        uint256 received = sale.buy{value: 0.1 ether}(9_900 * UNIT);
        assertEq(received, 9_900 * UNIT);
        assertEq(sale.totalSold(), 9_900 * UNIT);
    }

    function test_pausedSaleRejectsBuys() public {
        vm.prank(owner);
        sale.pause();
        vm.prank(buyer);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        sale.buy{value: 0.1 ether}(0);

        vm.prank(owner);
        sale.unpause();
        vm.prank(buyer);
        sale.buy{value: 0.1 ether}(0);
    }

    function test_paymentThatCannotReachTreasuryRevertsTheWholeBuy() public {
        XfnSale stuck = new XfnSale(token, PER_BNB, payable(address(new RejectingTreasury())), owner);
        token.transfer(address(stuck), 10_000 * UNIT);
        vm.prank(buyer);
        vm.expectRevert(XfnSale.PaymentForwardFailed.selector);
        stuck.buy{value: 0.1 ether}(0);
        assertEq(token.balanceOf(buyer), 0);
    }

    function test_onlyOwnerManagesTheSale() public {
        vm.startPrank(buyer);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, buyer));
        sale.pause();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, buyer));
        sale.withdrawUnsold(buyer, 1);
        vm.stopPrank();

        vm.prank(owner);
        sale.withdrawUnsold(owner, 500_000 * UNIT);
        assertEq(token.balanceOf(owner), 500_000 * UNIT);
        assertEq(sale.available(), 0);
    }

    function test_directCoinTransfersAreRejected() public {
        vm.prank(buyer);
        (bool ok,) = address(sale).call{value: 0.1 ether}("");
        assertFalse(ok);
    }

    function test_constructorRejectsBadSettings() public {
        vm.expectRevert(XfnSale.ZeroPrice.selector);
        new XfnSale(token, 0, treasury, owner);
        vm.expectRevert(XfnSale.ZeroAddress.selector);
        new XfnSale(token, PER_BNB, payable(address(0)), owner);
    }

    function testFuzz_buyerGetsExactlyTheQuote(uint96 paid) public {
        uint256 amount = sale.quote(paid);
        vm.assume(amount > 0 && amount <= sale.available());
        vm.deal(buyer, paid);
        vm.prank(buyer);
        assertEq(sale.buy{value: paid}(amount), amount);
        assertEq(treasury.balance, paid);
    }
}
