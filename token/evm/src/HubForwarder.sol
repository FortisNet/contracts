// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {InterledgerHub} from "./InterledgerHub.sol";

/// @dev Holds the XFN of one order between its two transfers. It can do two things with it, and only for the forwarder
///      that created it. It is the depositor of the second transfer, so a refund of that one comes back here.
contract ForwardingAccount {
    using SafeERC20 for IERC20;

    HubForwarder private immutable _forwarder = HubForwarder(msg.sender);

    modifier onlyForwarder() {
        require(msg.sender == address(_forwarder));
        _;
    }

    function lock(HubForwarder.Order calldata order, uint256 amount) external onlyForwarder returns (bytes32) {
        InterledgerHub hub = _forwarder.hub();
        IERC20(address(hub.token())).forceApprove(address(hub), amount);
        return hub.lockForBridge(
            order.destinationChainId,
            order.recipient,
            amount,
            order.minimumRecipientAmount,
            order.hashlock,
            uint64(block.timestamp) + order.refundWindow,
            uint64(block.timestamp) + order.burnWindow
        );
    }

    function release(address owner, uint256 amount) external onlyForwarder {
        IERC20(address(_forwarder.hub().token())).safeTransfer(owner, amount);
    }
}

/// @title FortisNet Hub Forwarder
/// @notice Sends XFN that arrives at the hub on to a third chain, without the sender doing anything here. The sender
///         puts an order's address, from `addressOf`, as the recipient of the transfer to this chain. Whatever arrives
///         at that address can only go where the order says, or to the order's owner.
/// @dev Holds no role and no funds, and the hub does not know it. An order's address is that of a contract which does
///      not exist yet and whose address depends on every field of the order. Whoever relays the order's transfer
///      therefore cannot change where it goes, and needs no permission to send it on.
/// @custom:website https://fortisnet.io
/// @custom:contact support@fortisnet.io
/// @custom:security-contact security@fortisnet.io
/// @custom:version 1.0.0
contract HubForwarder {
    struct Order {
        uint64 destinationChainId;
        /// @dev The final recipient, encoded for the destination's chain type.
        bytes32 recipient;
        /// @dev Least XFN to forward. Anything smaller at the address is not the transfer this order waits for.
        uint256 minimumAmount;
        /// @dev Least the final recipient accepts after the destination's bridge fee.
        uint256 minimumRecipientAmount;
        /// @dev For the second transfer. The same as the first one's lets one secret complete both.
        bytes32 hashlock;
        /// @dev Seconds from forwarding to `refundAfter` and `burnBefore`. Relative, so a slow first transfer cannot
        ///      make the second one impossible.
        uint32 refundWindow;
        uint32 burnWindow;
        /// @dev Account on this chain that gets the XFN if it cannot be forwarded or comes back.
        address owner;
        /// @dev Makes the address unique. Use a new one for each transfer.
        bytes32 salt;
    }

    bytes32 public constant ACCOUNT_CODE_HASH = keccak256(type(ForwardingAccount).creationCode);
    /// @dev Longest time an order may keep XFN in one attempt.
    uint32 public constant MAX_WINDOW = 30 days;

    InterledgerHub public immutable hub;
    /// @notice The first transfer that an order became, by order ID. Zero until it is forwarded.
    mapping(bytes32 orderId => bytes32 transferId) public forwarded;

    error InvalidOrder();
    error BelowMinimum(uint256 balance, uint256 minimum);
    error AlreadyForwarded(bytes32 transferId);
    error OnlyOwner();
    error NothingToRelease();

    event Forwarded(bytes32 indexed orderId, bytes32 indexed transferId, address indexed account, uint256 amount);
    event Released(bytes32 indexed orderId, address indexed owner, uint256 amount);

    constructor(InterledgerHub hub_) {
        require(address(hub_).code.length != 0);
        hub = hub_;
    }

    /// @notice Lock everything at the order's address for its final recipient. Anyone may call this once; after that,
    ///         only the owner can repeat it, if the transfer came back.
    /// @dev Were it open to everyone each time, somebody could keep returned XFN locked for ever.
    function forward(Order calldata order) external returns (bytes32 transferId) {
        checkOrder(order);
        bytes32 orderId = orderIdOf(order);
        if (forwarded[orderId] != bytes32(0) && msg.sender != order.owner) revert AlreadyForwarded(forwarded[orderId]);
        ForwardingAccount account = _account(orderId);
        uint256 amount = IERC20(address(hub.token())).balanceOf(address(account));
        if (amount < order.minimumAmount) revert BelowMinimum(amount, order.minimumAmount);
        transferId = account.lock(order, amount);
        if (forwarded[orderId] == bytes32(0)) forwarded[orderId] = transferId;
        emit Forwarded(orderId, transferId, address(account), amount);
    }

    /// @notice Send what is at the order's address to its owner. The owner may do this at any time. Once the order was
    ///         forwarded anyone may, so an owner without gas gets a returned transfer too.
    function release(Order calldata order) external {
        bytes32 orderId = orderIdOf(order);
        if (msg.sender != order.owner && forwarded[orderId] == bytes32(0)) revert OnlyOwner();
        ForwardingAccount account = _account(orderId);
        uint256 amount = IERC20(address(hub.token())).balanceOf(address(account));
        if (amount == 0) revert NothingToRelease();
        account.release(order.owner, amount);
        emit Released(orderId, order.owner, amount);
    }

    /// @notice Reverts if the order could never be forwarded. Wallets call this before the first transfer.
    /// @dev Whether the destination has an open route is for the hub to say, when the order is forwarded.
    function checkOrder(Order calldata order) public view {
        address token = address(hub.token());
        if (
            order.owner == address(0) || order.owner == address(hub) || order.owner == token || order.refundWindow == 0
                || order.burnWindow <= order.refundWindow || order.burnWindow > MAX_WINDOW || order.hashlock == bytes32(0)
                || order.minimumAmount == 0 || order.minimumRecipientAmount > order.minimumAmount
        ) revert InvalidOrder();
    }

    /// @notice Depends on this chain and contract, so the same order elsewhere is another one.
    function orderIdOf(Order calldata order) public view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(this), order));
    }

    /// @notice The recipient to put in the transfer to this chain.
    function addressOf(Order calldata order) external view returns (address) {
        return _addressOf(orderIdOf(order));
    }

    function _addressOf(bytes32 orderId) private view returns (address) {
        return address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), orderId, ACCOUNT_CODE_HASH))))
        );
    }

    function _account(bytes32 orderId) private returns (ForwardingAccount) {
        address account = _addressOf(orderId);
        if (account.code.length == 0) new ForwardingAccount{salt: orderId}();
        return ForwardingAccount(account);
    }
}
