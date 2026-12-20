// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {AccessControlDefaultAdminRules} from
    "@openzeppelin/contracts/access/extensions/AccessControlDefaultAdminRules.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Address} from "@openzeppelin/contracts/utils/Address.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title Generic HTLC Escrow
/// @notice Hash-time-locked escrow for ETH and ERC-20 tokens. A depositor locks funds for a
///         beneficiary under a hashlock and an expiry. Before the expiry the beneficiary can claim
///         them by revealing the secret; from the expiry on, the depositor can take them back.
/// @dev The hashlock is SHA-256 of the 32-byte secret, as in Interledger conditions.
/// @custom:website https://fortisnet.io
/// @custom:contact support@fortisnet.io
/// @custom:security-contact security@fortisnet.io
/// @custom:version 1.0.0
contract HTLCEscrow is AccessControlDefaultAdminRules, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using Address for address payable;

    bytes32 public constant RECOVERY_ROLE = keccak256("RECOVERY_ROLE");

    enum Status {
        None,
        Locked,
        Claimed,
        Refunded
    }

    struct Escrow {
        address depositor;
        address beneficiary;
        address token; // address(0) means native ETH
        uint256 amount;
        bytes32 hashlock;
        uint64 expiry;
        Status status;
    }

    uint256 private _nonce;
    uint256 public reservedNative;
    mapping(address token => uint256 amount) public reservedToken;
    mapping(bytes32 escrowId => Escrow escrow) public escrows;

    error InvalidAddress();
    error InvalidAmount();
    error InvalidExpiry();
    error InvalidHashlock();
    error EscrowAlreadyExists();
    error InvalidEscrowStatus();
    error UnauthorizedBeneficiary();
    error InvalidPreimage();
    error NotExpired();
    error Expired();
    error NotRecoverable();

    event EscrowCreated(
        bytes32 indexed escrowId,
        address indexed depositor,
        address indexed beneficiary,
        address token,
        uint256 amount,
        bytes32 hashlock,
        uint64 expiry
    );
    event EscrowClaimed(bytes32 indexed escrowId, bytes32 indexed preimage);
    event EscrowRefunded(bytes32 indexed escrowId);
    event RecoveredERC20(address indexed token, address indexed recipient, uint256 amount);
    event RecoveredNative(address indexed recipient, uint256 amount);
    event NativeReceived(address indexed sender, uint256 amount);

    constructor(address admin) AccessControlDefaultAdminRules(2 days, admin) {
        // Unreachable: `AccessControlDefaultAdminRules` runs first and rejects a zero admin with its
        // own error. Kept as defence in depth against a change to the inheritance list.
        if (admin == address(0)) revert InvalidAddress();
        _grantRole(RECOVERY_ROLE, admin);
    }

    /// @notice Lock ERC-20 tokens for `beneficiary`. Approve this contract first. The escrow records the
    ///         amount actually received, which can be less for fee-charging tokens.
    /// @param hashlock `sha256(secret)`; see `hashPreimage`.
    /// @param expiry Unix time from which the depositor may refund.
    function lockToken(IERC20 token, address beneficiary, uint256 amount, bytes32 hashlock, uint64 expiry)
        external
        nonReentrant
        returns (bytes32 escrowId)
    {
        if (address(token) == address(0)) revert InvalidAddress();
        if (amount == 0) revert InvalidAmount();
        _validateLock(beneficiary, hashlock, expiry);

        uint256 beforeBalance = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), amount);
        uint256 received = token.balanceOf(address(this)) - beforeBalance;
        if (received == 0) revert InvalidAmount();

        escrowId = _create(msg.sender, beneficiary, address(token), received, hashlock, expiry);
        reservedToken[address(token)] += received;
    }

    /// @notice Lock the ETH sent with this call for `beneficiary`.
    function lockNative(address beneficiary, bytes32 hashlock, uint64 expiry)
        external
        payable
        nonReentrant
        returns (bytes32 escrowId)
    {
        if (msg.value == 0) revert InvalidAmount();
        _validateLock(beneficiary, hashlock, expiry);
        escrowId = _create(msg.sender, beneficiary, address(0), msg.value, hashlock, expiry);
        reservedNative += msg.value;
    }

    /// @notice Claim an escrow by revealing its secret. Beneficiary only, before the expiry.
    function claim(bytes32 escrowId, bytes32 preimage) external nonReentrant {
        Escrow storage escrow = escrows[escrowId];
        if (escrow.status != Status.Locked) revert InvalidEscrowStatus();
        if (msg.sender != escrow.beneficiary) revert UnauthorizedBeneficiary();
        // The expiry second itself belongs to the refund, so claim and refund never overlap.
        if (block.timestamp >= escrow.expiry) revert Expired();
        if (sha256(abi.encodePacked(preimage)) != escrow.hashlock) revert InvalidPreimage();

        escrow.status = Status.Claimed;
        _releaseReserved(escrow);
        _send(escrow.token, payable(escrow.beneficiary), escrow.amount);
        emit EscrowClaimed(escrowId, preimage);
    }

    /// @notice Take back an unclaimed escrow. Depositor only, from the expiry on.
    function refund(bytes32 escrowId) external nonReentrant {
        Escrow storage escrow = escrows[escrowId];
        if (escrow.status != Status.Locked) revert InvalidEscrowStatus();
        if (msg.sender != escrow.depositor) revert UnauthorizedBeneficiary();
        if (block.timestamp < escrow.expiry) revert NotExpired();

        escrow.status = Status.Refunded;
        _releaseReserved(escrow);
        _send(escrow.token, payable(escrow.depositor), escrow.amount);
        emit EscrowRefunded(escrowId);
    }

    /// @notice Return ERC-20 tokens sent here outside an escrow. Escrowed balances cannot be touched.
    function recoverERC20(IERC20 token, address recipient, uint256 amount) external onlyRole(RECOVERY_ROLE) {
        if (address(token) == address(0) || recipient == address(0)) revert InvalidAddress();
        uint256 available = token.balanceOf(address(this)) - reservedToken[address(token)];
        if (amount == 0 || amount > available) revert NotRecoverable();
        token.safeTransfer(recipient, amount);
        emit RecoveredERC20(address(token), recipient, amount);
    }

    /// @notice Return ETH sent here outside an escrow. Escrowed ETH cannot be touched.
    function recoverNative(address payable recipient, uint256 amount) external onlyRole(RECOVERY_ROLE) {
        if (recipient == address(0)) revert InvalidAddress();
        uint256 available = address(this).balance - reservedNative;
        if (amount == 0 || amount > available) revert NotRecoverable();
        recipient.sendValue(amount);
        emit RecoveredNative(recipient, amount);
    }

    receive() external payable {
        emit NativeReceived(msg.sender, msg.value);
    }

    /// @notice The hashlock for a secret: `sha256(preimage)`.
    function hashPreimage(bytes32 preimage) external pure returns (bytes32) {
        return sha256(abi.encodePacked(preimage));
    }

    function _validateLock(address beneficiary, bytes32 hashlock, uint64 expiry) private view {
        if (beneficiary == address(0)) revert InvalidAddress();
        if (hashlock == bytes32(0)) revert InvalidHashlock();
        if (expiry <= block.timestamp) revert InvalidExpiry();
    }

    function _create(
        address depositor,
        address beneficiary,
        address token,
        uint256 amount,
        bytes32 hashlock,
        uint64 expiry
    ) private returns (bytes32 escrowId) {
        escrowId = keccak256(
            abi.encode(block.chainid, address(this), _nonce++, depositor, beneficiary, token, amount, hashlock, expiry)
        );
        // Unreachable while the nonce is part of the id: two locks can never share one. Kept as a
        // tripwire against a future change to the id derivation.
        if (escrows[escrowId].status != Status.None) revert EscrowAlreadyExists();
        escrows[escrowId] = Escrow(depositor, beneficiary, token, amount, hashlock, expiry, Status.Locked);
        emit EscrowCreated(escrowId, depositor, beneficiary, token, amount, hashlock, expiry);
    }

    function _releaseReserved(Escrow storage escrow) private {
        if (escrow.token == address(0)) reservedNative -= escrow.amount;
        else reservedToken[escrow.token] -= escrow.amount;
    }

    function _send(address token, address payable recipient, uint256 amount) private {
        if (token == address(0)) recipient.sendValue(amount);
        else IERC20(token).safeTransfer(recipient, amount);
    }
}
