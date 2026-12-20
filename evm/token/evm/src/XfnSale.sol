// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title XFN fixed-price sale
/// @notice Sells XFN for the chain's native coin (ETH, BNB, ...) at a price fixed at deployment.
///         The buyer pays and receives XFN in the same transaction; the payment goes straight to
///         the treasury, so the contract never holds buyers' coins. It sells only the XFN the
///         owner has deposited, and stops when that runs out.
/// @dev The price cannot change after deployment: a different price is a new sale contract.
contract XfnSale is Ownable2Step, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice The token being sold.
    IERC20 public immutable token;

    /// @notice XFN base units paid out per 1e18 wei of native coin (per whole ETH or BNB).
    uint256 public immutable xfnPerNative;

    /// @notice Where every payment is forwarded.
    address payable public immutable treasury;

    /// @notice XFN base units sold so far, as received by buyers.
    uint256 public totalSold;

    event Purchased(address indexed buyer, uint256 paid, uint256 xfnReceived);
    event UnsoldWithdrawn(address indexed to, uint256 amount);

    error ZeroAddress();
    error ZeroPrice();
    error NothingToBuy();
    error SoldOut(uint256 requested, uint256 available);
    error ReceivedTooLittle(uint256 received, uint256 minimum);
    error PaymentForwardFailed();

    constructor(IERC20 token_, uint256 xfnPerNative_, address payable treasury_, address owner_) Ownable(owner_) {
        if (address(token_) == address(0) || treasury_ == address(0)) revert ZeroAddress();
        if (xfnPerNative_ == 0) revert ZeroPrice();
        token = token_;
        xfnPerNative = xfnPerNative_;
        treasury = treasury_;
    }

    /// @notice XFN base units that `paid` wei buys, before any token transfer fee.
    function quote(uint256 paid) public view returns (uint256) {
        return paid * xfnPerNative / 1e18;
    }

    /// @notice XFN still for sale.
    function available() public view returns (uint256) {
        return token.balanceOf(address(this));
    }

    /// @notice Buy XFN with the native coin sent. Reverts if less than `minXfnOut` would arrive
    ///         (for example if a token transfer fee was switched on after the buyer reviewed it).
    function buy(uint256 minXfnOut) external payable nonReentrant whenNotPaused returns (uint256 received) {
        uint256 amount = quote(msg.value);
        if (amount == 0) revert NothingToBuy();
        uint256 stock = available();
        if (amount > stock) revert SoldOut(amount, stock);

        uint256 before = token.balanceOf(msg.sender);
        token.safeTransfer(msg.sender, amount);
        received = token.balanceOf(msg.sender) - before;
        if (received < minXfnOut) revert ReceivedTooLittle(received, minXfnOut);
        totalSold += received;

        (bool ok,) = treasury.call{value: msg.value}("");
        if (!ok) revert PaymentForwardFailed();

        emit Purchased(msg.sender, msg.value, received);
    }

    /// @notice Stop sales. Purchases revert until `unpause`.
    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    /// @notice Take back unsold XFN, for example when the sale ends.
    function withdrawUnsold(address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        token.safeTransfer(to, amount);
        emit UnsoldWithdrawn(to, amount);
    }

    /// @notice Return any other ERC-20 sent here by mistake.
    function recoverERC20(IERC20 other, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        other.safeTransfer(to, amount);
    }
}
