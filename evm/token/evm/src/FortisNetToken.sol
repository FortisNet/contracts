// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {AccessControlDefaultAdminRules} from
    "@openzeppelin/contracts/access/extensions/AccessControlDefaultAdminRules.sol";
import {EIP7702Utils} from "@openzeppelin/contracts/account/utils/EIP7702Utils.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Burnable} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {ChainTypes} from "./ChainTypes.sol";

/// @title FortisNet Token (XFN)
/// @notice A cross-chain ERC-20 with a 2 billion supply cap. Tokens move between chains by being
///         burned on one chain and minted on the other through the bridge. Holders' tokens can
///         always be transferred and burned: there is no pause, blacklist or forced transfer.
/// @custom:website https://fortisnet.io
/// @custom:contact support@fortisnet.io
/// @custom:security-contact security@fortisnet.io
/// @custom:version 1.0.0
contract FortisNetToken is ERC20, ERC20Permit, ERC20Burnable, AccessControlDefaultAdminRules, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @dev A proposed counterpart chain.
    struct PendingChain {
        /// @dev `ChainTypes` layout it will be registered with.
        uint8 chainType;
        /// @dev Earliest activation time; zero when nothing is pending.
        uint48 readyAt;
        /// @dev Administrator epoch it was proposed in; void in any other.
        uint64 epoch;
    }

    /// @dev What a bridge mint settled, indexed by transfer ID.
    struct BridgeMintRecord {
        /// @dev Chain the tokens were burned on.
        uint64 sourceChainId;
        /// @dev Position of the burn in its source transaction (the EVM `logIndex`); see `ChainTypes`.
        uint32 sourceBurnIndex;
        /// @dev Account that received the net amount.
        address recipient;
        /// @dev Source burn transaction ID (its hash on an EVM chain); see `ChainTypes`.
        bytes32 sourceBurnReference;
        /// @dev Amount burned on the source chain, before the bridge fee.
        uint128 grossAmount;
        /// @dev Amount minted to `recipient` after the bridge fee.
        uint128 recipientAmount;
    }

    // ------------------------------------------------------------------------
    // CONSTANTS
    // ------------------------------------------------------------------------

    /// @dev Initial wait for an administrator handover. The administrator can change it later.
    uint48 public constant ADMIN_DELAY = 2 days;
    /// @dev Fixed wait before a proposal can be activated. Not adjustable by any role.
    uint48 public constant CONFIG_DELAY = 2 days;
    /// @dev How long a proposal stays activatable once ready; after that it expires.
    uint48 public constant PROPOSAL_WINDOW = 7 days;
    uint8 public constant TOKEN_DECIMALS = 6;
    /// @dev Supply cap on this chain: 2,000,000,000 XFN.
    uint256 public constant MAX_SUPPLY = 2_000_000_000 * 10 ** TOKEN_DECIMALS;
    /// @dev Initial per-mint bridge limit: 1,000,000 XFN.
    uint256 public constant DEFAULT_MAX_BRIDGE_MINT_AMOUNT = 1_000_000 * 10 ** TOKEN_DECIMALS;
    /// @dev 10,000 basis points = 100%.
    uint128 public constant BPS_DENOMINATOR = 10_000;
    /// @dev Fee ceiling for both fees: 200 basis points (2%). Cannot be raised.
    uint256 public constant MAX_FEE_BPS = 200;

    // ------------------------------------------------------------------------
    // ROLES
    // ------------------------------------------------------------------------
    // The constructor grants BRIDGE_MINTER_PAUSE_ROLE, FEE_EXEMPT_ROLE and RECOVERY_ROLE to the
    // administrator. Move BRIDGE_MINTER_PAUSE_ROLE to an emergency Safe right after deployment: a
    // pause or cancel held by a Timelock waits out the Timelock's delay. Never renounce the
    // administrator role while bridge minting may need resuming; only the administrator can unpause.
    bytes32 public constant BRIDGE_MINTER_PAUSE_ROLE = keccak256("BRIDGE_MINTER_PAUSE_ROLE");
    bytes32 public constant BRIDGE_MINTER_ROLE = keccak256("BRIDGE_MINTER_ROLE");
    bytes32 public constant FEE_EXEMPT_ROLE = keccak256("FEE_EXEMPT_ROLE");
    bytes32 public constant RECOVERY_ROLE = keccak256("RECOVERY_ROLE");

    // ------------------------------------------------------------------------
    // STORAGE
    // ------------------------------------------------------------------------

    /// @dev Transfer fee in basis points.
    uint16 private _transferFeeBps;

    /// @dev Bridge-mint fee in basis points.
    uint16 private _bridgeFeeBps;

    /// @dev Receives both fees.
    address private _treasury;

    /// @dev Whether bridge minting is paused.
    bool private _bridgePaused;

    /// @dev The only holder of `BRIDGE_MINTER_ROLE`; zero when none.
    address private _bridgeMinter;

    /// @dev Proposed bridge minter; zero when none.
    address private _pendingBridgeMinter;

    uint48 private _pendingBridgeMinterReadyAt;

    uint64 private _pendingBridgeMinterEpoch;

    /// @dev Proposed higher per-mint limit; zero when none.
    uint256 private _pendingMaxBridgeMintAmount;

    uint48 private _pendingMaxBridgeMintAmountReadyAt;

    uint64 private _pendingMaxBridgeMintAmountEpoch;

    /// @dev Incremented on every administrator handover or renounce. A proposal is valid only in the
    ///      epoch it was made in, so pending proposals never outlive the administrator that made them.
    uint64 private _proposalEpoch;

    /// @dev Largest gross amount one `mintForBridge` call may mint.
    uint256 private _maxBridgeMintAmount;

    mapping(bytes32 transferId => BridgeMintRecord) private _bridgeMintRecords;

    /// @notice Transfer ID that already minted a given source burn (see `computeSourceBurnId`).
    /// @dev Keyed by chain, transaction and position, because one transaction can contain several burns.
    mapping(bytes32 sourceBurnId => bytes32 transferId) public bridgeMintTransferIdsBySourceBurn;

    /// @dev Registered counterpart chains and their `ChainTypes` layout; zero means not registered.
    mapping(uint64 chainId => uint8 chainType) private _chainTypes;

    mapping(uint64 chainId => PendingChain) private _pendingChains;

    // ------------------------------------------------------------------------
    // ERRORS
    // ------------------------------------------------------------------------

    error AdminCannotBeBridgeMinter(address account);
    error BridgeMinterCannotHoldRecoveryRole(address account);
    error BridgeMinterMustBeContract(address account);
    error BridgeMinterMustNotBeDelegatedEOA(address account);
    error BridgeMinterMustStayFeeExempt(address bridgeMinter);
    error BridgeMinterRoleManagedBySetter();
    error BridgeMinterUnchanged();
    error BridgeMintingPaused();
    error BridgeMintAmountTooHigh(uint256 requestedAmount, uint256 maximumAmount);
    error BridgeTransferAlreadyMinted(bytes32 transferId);
    error CapExceeded(uint256 requestedSupply, uint256 maxSupply);
    error ChainAlreadyProposed(uint64 chainId);
    error ChainAlreadyRegistered(uint64 chainId);
    error ChainNotRegistered(uint64 chainId);
    error FeeProductExceedsUint128(uint256 product, uint256 maximum);
    error FeeTooHigh(uint256 requestedFeeBps, uint256 maximumFeeBps);
    error InvalidAddress();
    error InvalidAmount();
    error InvalidBridgeBurnEvidence();
    error InvalidBridgeMintEvidence();
    error InvalidBridgeMintLimit(uint256 requestedLimit);
    error InvalidChainId(uint64 chainId);
    error InvalidChainType(uint8 chainType);
    error MinimumRecipientAmountNotMet(uint256 recipientAmount, uint256 minimumRecipientAmount);
    error BridgeMintLimitIncreaseRequiresProposal(uint256 requestedLimit, uint256 currentLimit);
    error NoPendingBridgeMinter();
    error NoPendingChain(uint64 chainId);
    error NoPendingMaxBridgeMintAmount();
    error ProposalExpired(uint48 expiredAt);
    error ProposalNotReady(uint48 readyAt);
    error SourceBurnAlreadyMinted(bytes32 sourceBurnId, bytes32 transferId);
    error TreasuryCannotHoldRecoveryRole(address account);
    error TreasuryMustStayFeeExempt(address treasury);
    error TreasuryRequiredForNonZeroFees();

    // ------------------------------------------------------------------------
    // EVENTS
    // ------------------------------------------------------------------------

    event GenesisMint(address indexed recipient, uint256 amount);
    event BridgeBurn(
        bytes32 indexed transferId, address indexed bridge, uint64 indexed destinationChainId, uint128 amount
    );
    event BridgeFeeCollected(
        bytes32 indexed transferId,
        address indexed recipient,
        address indexed treasury,
        uint128 grossAmount,
        uint128 feeAmount
    );
    event BridgeFeeUpdated(uint16 previousFeeBps, uint16 newFeeBps);
    event BridgePaused(address indexed account);
    event BridgeUnpaused(address indexed account);
    event BridgeMinterUpdated(address indexed previousBridgeMinter, address indexed newBridgeMinter);
    event BridgeMinterProposed(address indexed candidate, uint48 readyAt);
    event BridgeMinterProposalCancelled(address indexed candidate);
    event MaxBridgeMintAmountProposed(uint256 newLimit, uint48 readyAt);
    event MaxBridgeMintAmountProposalCancelled(uint256 newLimit);
    event ProposalsInvalidated(uint64 newEpoch);
    event MaxBridgeMintAmountUpdated(uint256 previousLimit, uint256 newLimit);
    event BridgeMint(
        bytes32 indexed transferId,
        uint64 indexed sourceChainId,
        bytes32 sourceBurnReference,
        uint32 sourceBurnIndex,
        address indexed recipient,
        uint128 grossAmount,
        uint128 recipientAmount
    );
    event ChainRegistered(uint64 indexed chainId, uint8 chainType);
    event ChainProposed(uint64 indexed chainId, uint8 chainType, uint48 readyAt);
    event ChainProposalCancelled(uint64 indexed chainId);
    event RecoveredERC20(address indexed token, address indexed recipient, uint256 amount);
    event TransferFeeCollected(
        address indexed from, address indexed to, address indexed treasury, uint128 grossAmount, uint128 feeAmount
    );
    event TransferFeeUpdated(uint16 previousFeeBps, uint16 newFeeBps);
    event TreasuryUpdated(address indexed previousTreasury, address indexed newTreasury);

    // ------------------------------------------------------------------------
    // MODIFIERS
    // ------------------------------------------------------------------------

    /// @dev The administrator or the emergency pauser. Cancelling only removes authority that was
    ///      never granted, so the pauser may do it too, and in one transaction rather than after a
    ///      Timelock delay. A compromised pauser can at most block proposals until it is replaced.
    modifier onlyCanceller() {
        if (!hasRole(DEFAULT_ADMIN_ROLE, _msgSender()) && !hasRole(BRIDGE_MINTER_PAUSE_ROLE, _msgSender())) {
            revert AccessControlUnauthorizedAccount(_msgSender(), BRIDGE_MINTER_PAUSE_ROLE);
        }
        _;
    }

    modifier nonZeroAddress(address account) {
        if (account == address(0)) revert InvalidAddress();
        _;
    }

    // ------------------------------------------------------------------------
    // CONSTRUCTOR AND PUBLIC HELPERS
    // ------------------------------------------------------------------------

    /// @param admin Governance account (a TimelockController run by a Safe). Receives the
    ///        administrator role, the genesis supply and the bootstrap roles.
    /// @param initialSupply Genesis supply minted to `admin`, in base units (6 decimals). Use the full
    ///        amount on one chain and zero on every other; it can never be minted again.
    /// @dev Both arguments are part of the CREATE2 init code, so a different `initialSupply` gives a
    ///      different address. Reverts with `CapExceeded` above `MAX_SUPPLY`.
    constructor(address admin, uint256 initialSupply)
        ERC20("FortisNet Token", "XFN")
        ERC20Permit("FortisNet Token")
        AccessControlDefaultAdminRules(ADMIN_DELAY, admin)
    {
        // Defence in depth: OpenZeppelin already rejects a zero admin before this line runs.
        if (admin == address(0)) revert InvalidAddress();

        // The bridge fee is computed in uint128; fail at deployment if the constants ever allow overflow.
        if (MAX_SUPPLY * MAX_FEE_BPS > type(uint128).max) {
            revert FeeProductExceedsUint128(MAX_SUPPLY * MAX_FEE_BPS, type(uint128).max);
        }

        _grantRole(BRIDGE_MINTER_PAUSE_ROLE, admin);
        _grantRole(FEE_EXEMPT_ROLE, admin);
        _grantRole(RECOVERY_ROLE, admin);
        _maxBridgeMintAmount = DEFAULT_MAX_BRIDGE_MINT_AMOUNT;
        // Log the initial limit so the limit's history can be rebuilt from events alone.
        emit MaxBridgeMintAmountUpdated(0, DEFAULT_MAX_BRIDGE_MINT_AMOUNT);

        if (initialSupply != 0) {
            _mint(admin, initialSupply);
            emit GenesisMint(admin, initialSupply);
        }
    }

    /// @notice Number of decimals: 6.
    function decimals() public pure override returns (uint8) {
        return TOKEN_DECIMALS;
    }

    /// @notice The record of a bridge mint; all zero for an unknown transfer ID.
    /// @dev The bridge fee charged is `grossAmount - recipientAmount`.
    function getBridgeMintRecords(bytes32 transferId) external view returns (BridgeMintRecord memory) {
        return _bridgeMintRecords[transferId];
    }

    /// @notice The replay key of a source burn, as used by `bridgeMintTransferIdsBySourceBurn`.
    /// @param sourceChainId Chain the burn happened on.
    /// @param sourceBurnReference Burn transaction ID; see `ChainTypes`.
    /// @param sourceBurnIndex Position of the burn in that transaction; see `ChainTypes`.
    function computeSourceBurnId(uint64 sourceChainId, bytes32 sourceBurnReference, uint32 sourceBurnIndex)
        public
        pure
        returns (bytes32 sourceBurnId)
    {
        return keccak256(abi.encode(sourceChainId, sourceBurnReference, sourceBurnIndex));
    }

    /// @notice How a transfer of `value` from `from` to `to` would split between the recipient and the
    ///         treasury under the current fee. The fee is taken out of `value`, not added on top.
    /// @dev Ignores balance and allowance. Reverts with `InvalidAmount` if `value` exceeds `MAX_SUPPLY`.
    /// @return netToRecipient Amount `to` would receive.
    /// @return feeToTreasury Amount the treasury would receive.
    function quoteTransfer(address from, address to, uint256 value)
        external
        view
        returns (uint256 netToRecipient, uint256 feeToTreasury)
    {
        if (value > MAX_SUPPLY) revert InvalidAmount();
        (feeToTreasury,) = _transferFeeFor(from, to, value);
        netToRecipient = value - feeToTreasury;
    }

    // ------------------------------------------------------------------------
    // ROLES
    // ------------------------------------------------------------------------

    /// @notice Grant a role. `BRIDGE_MINTER_ROLE` cannot be granted here (use the bridge-minter
    ///         proposal), and `RECOVERY_ROLE` cannot go to the treasury or the bridge minter.
    /// @dev Those two are fee-exempt by office, and fee exemption plus `RECOVERY_ROLE` is full
    ///      recovery authority.
    function grantRole(bytes32 role, address account) public override(AccessControlDefaultAdminRules) {
        if (role == BRIDGE_MINTER_ROLE) {
            _checkRole(getRoleAdmin(role));
            revert BridgeMinterRoleManagedBySetter();
        }
        if (role == RECOVERY_ROLE && account != address(0) && account == _treasury) {
            _checkRole(getRoleAdmin(role));
            revert TreasuryCannotHoldRecoveryRole(account);
        }
        if (role == RECOVERY_ROLE && account != address(0) && account == _bridgeMinter) {
            _checkRole(getRoleAdmin(role));
            revert BridgeMinterCannotHoldRecoveryRole(account);
        }
        super.grantRole(role, account);
    }

    /// @notice Revoke a role. `BRIDGE_MINTER_ROLE` cannot be revoked here (use `clearBridgeMinter`),
    ///         and the treasury and bridge minter keep `FEE_EXEMPT_ROLE` while in office.
    /// @dev Without the exemption the treasury would pay fees to itself, making quotes and mint
    ///      records wrong, and users would pay the transfer fee when locking into and refunding from
    ///      the bridge on top of the bridge fee.
    function revokeRole(bytes32 role, address account) public override(AccessControlDefaultAdminRules) {
        if (role == BRIDGE_MINTER_ROLE) {
            _checkRole(getRoleAdmin(role));
            revert BridgeMinterRoleManagedBySetter();
        }
        if (role == FEE_EXEMPT_ROLE && account != address(0) && account == _treasury) {
            _checkRole(getRoleAdmin(role));
            revert TreasuryMustStayFeeExempt(account);
        }
        if (role == FEE_EXEMPT_ROLE && account != address(0) && account == _bridgeMinter) {
            _checkRole(getRoleAdmin(role));
            revert BridgeMinterMustStayFeeExempt(account);
        }
        super.revokeRole(role, account);
    }

    /// @notice Renounce one of your roles, with the same exceptions as `revokeRole`. When the
    ///         administrator renounces, all pending proposals are voided.
    function renounceRole(bytes32 role, address account) public override(AccessControlDefaultAdminRules) {
        if (role == BRIDGE_MINTER_ROLE) {
            if (account != _msgSender()) revert AccessControlBadConfirmation();
            revert BridgeMinterRoleManagedBySetter();
        }
        if (role == FEE_EXEMPT_ROLE && account != address(0) && account == _treasury) {
            if (account != _msgSender()) revert AccessControlBadConfirmation();
            revert TreasuryMustStayFeeExempt(account);
        }
        if (role == FEE_EXEMPT_ROLE && account != address(0) && account == _bridgeMinter) {
            if (account != _msgSender()) revert AccessControlBadConfirmation();
            revert BridgeMinterMustStayFeeExempt(account);
        }
        // Checked before the call: anyone may "renounce" a role they do not hold, and that must not
        // void the administrator's proposals.
        bool adminRenounces = role == DEFAULT_ADMIN_ROLE && account == defaultAdmin();
        super.renounceRole(role, account);
        if (adminRenounces) _invalidateProposals();
    }

    /// @dev Refuses the bridge minter as the next administrator, so one account can never both
    ///      authorise and perform issuance. `_checkBridgeMinterSeparation` covers the reverse order.
    function _beginDefaultAdminTransfer(address newAdmin) internal override {
        if (newAdmin != address(0) && newAdmin == _bridgeMinter) revert AdminCannotBeBridgeMinter(newAdmin);
        super._beginDefaultAdminTransfer(newAdmin);
    }

    /// @dev On handover, removes the outgoing administrator's pause, recovery and fee-exempt roles
    ///      (keeping the exemption if it is the treasury) and voids its pending proposals. Nothing is
    ///      granted to the successor. Runs in the acceptance, so a lost outgoing key cannot block it.
    function _acceptDefaultAdminTransfer() internal override {
        address outgoing = defaultAdmin();
        (address incoming,) = pendingDefaultAdmin();
        super._acceptDefaultAdminTransfer();
        if (outgoing == incoming) return;

        _revokeRole(BRIDGE_MINTER_PAUSE_ROLE, outgoing);
        _revokeRole(RECOVERY_ROLE, outgoing);
        if (outgoing != _treasury) _revokeRole(FEE_EXEMPT_ROLE, outgoing);
        _invalidateProposals();
    }

    /// @notice The bridge contract currently allowed to mint and burn for bridging.
    function getBridgeMinter() external view returns (address) {
        return _bridgeMinter;
    }

    /// @notice The proposed bridge minter and its activation window; all zero when none is pending.
    function getPendingBridgeMinter() external view returns (address candidate, uint48 readyAt, uint48 expiresAt) {
        readyAt = _pendingBridgeMinterReadyAt;
        if (!_isLive(readyAt, _pendingBridgeMinterEpoch)) return (address(0), 0, 0);
        return (_pendingBridgeMinter, readyAt, readyAt + PROPOSAL_WINDOW);
    }

    /// @notice Propose a new bridge minter, activatable after `CONFIG_DELAY`. Replaces any pending
    ///         proposal and restarts the clock.
    /// @dev The candidate may be an undeployed CREATE2 address; code is checked at activation. Review
    ///      its code during the delay, and cancel if there is none to review by `readyAt`.
    function proposeBridgeMinter(address candidate) external onlyRole(DEFAULT_ADMIN_ROLE) {
        // The token itself would pass the code check but could never call back in.
        if (candidate == address(0) || candidate == address(this)) revert InvalidAddress();
        if (candidate == _bridgeMinter) revert BridgeMinterUnchanged();
        _checkBridgeMinterSeparation(candidate);

        if (_isLive(_pendingBridgeMinterReadyAt, _pendingBridgeMinterEpoch)) {
            emit BridgeMinterProposalCancelled(_pendingBridgeMinter);
        }

        uint48 readyAt = uint48(block.timestamp) + CONFIG_DELAY;
        _pendingBridgeMinter = candidate;
        _pendingBridgeMinterReadyAt = readyAt;
        _pendingBridgeMinterEpoch = _proposalEpoch;
        emit BridgeMinterProposed(candidate, readyAt);
    }

    /// @notice Cancel the pending bridge-minter proposal. Administrator or emergency pauser.
    function cancelBridgeMinterProposal() external onlyCanceller {
        if (!_isLive(_pendingBridgeMinterReadyAt, _pendingBridgeMinterEpoch)) revert NoPendingBridgeMinter();
        emit BridgeMinterProposalCancelled(_pendingBridgeMinter);
        _deletePendingBridgeMinter();
    }

    /// @notice Appoint the proposed bridge minter. Anyone may call this once the proposal is ready.
    /// @dev Re-checks the candidate, which must now be a contract and not an EIP-7702 delegated
    ///      account. The new minter receives `BRIDGE_MINTER_ROLE` and `FEE_EXEMPT_ROLE`; the previous
    ///      one loses both (keeping the exemption if it is also the treasury).
    function activateBridgeMinter() external {
        uint48 readyAt = _pendingBridgeMinterReadyAt;
        if (!_isCurrent(readyAt, _pendingBridgeMinterEpoch)) revert NoPendingBridgeMinter();
        _checkActivationWindow(readyAt);
        address candidate = _pendingBridgeMinter;

        _checkBridgeMinterSeparation(candidate);
        if (candidate.code.length == 0) revert BridgeMinterMustBeContract(candidate);
        if (EIP7702Utils.fetchDelegate(candidate) != address(0)) {
            revert BridgeMinterMustNotBeDelegatedEOA(candidate);
        }

        _deletePendingBridgeMinter();
        _replaceBridgeMinter(candidate);
    }

    /// @notice Remove the bridge minter now, stopping bridge mints and burns on this chain. Also
    ///         cancels any pending minter proposal.
    /// @dev An emergency stop. Transfers already burned toward the cleared bridge can only be minted
    ///      if that same bridge is appointed again, so drain the route first when retiring it on purpose.
    function clearBridgeMinter() external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (_bridgeMinter == address(0)) revert BridgeMinterUnchanged();
        if (_isLive(_pendingBridgeMinterReadyAt, _pendingBridgeMinterEpoch)) {
            emit BridgeMinterProposalCancelled(_pendingBridgeMinter);
        }
        _deletePendingBridgeMinter();
        _replaceBridgeMinter(address(0));
    }

    function _deletePendingBridgeMinter() private {
        delete _pendingBridgeMinter;
        delete _pendingBridgeMinterReadyAt;
        delete _pendingBridgeMinterEpoch;
    }

    /// @dev Proposed in the current administrator's epoch (it may still be early or expired).
    function _isCurrent(uint48 readyAt, uint64 epoch) private view returns (bool) {
        return readyAt != 0 && epoch == _proposalEpoch;
    }

    /// @dev Current and not yet expired.
    function _isLive(uint48 readyAt, uint64 epoch) private view returns (bool) {
        return _isCurrent(readyAt, epoch) && block.timestamp <= uint256(readyAt) + PROPOSAL_WINDOW;
    }

    function _checkActivationWindow(uint48 readyAt) private view {
        if (block.timestamp < readyAt) revert ProposalNotReady(readyAt);
        uint48 expiresAt = readyAt + PROPOSAL_WINDOW;
        if (block.timestamp > expiresAt) revert ProposalExpired(expiresAt);
    }

    function _invalidateProposals() private {
        uint64 epoch = ++_proposalEpoch;
        emit ProposalsInvalidated(epoch);
    }

    /// @dev Checked at proposal and again at activation.
    function _checkBridgeMinterSeparation(address candidate) private view {
        // The minter must not be the administrator, current or pending: one account must never both
        // authorise and perform issuance. (A Safe that controls the administrator cannot be detected.)
        if (candidate == defaultAdmin()) revert AdminCannotBeBridgeMinter(candidate);
        (address pendingAdmin,) = pendingDefaultAdmin();
        if (candidate == pendingAdmin) revert AdminCannotBeBridgeMinter(candidate);
        // The minter becomes fee-exempt, so it must not already hold the other half of recovery.
        if (hasRole(RECOVERY_ROLE, candidate)) revert BridgeMinterCannotHoldRecoveryRole(candidate);
    }

    /// @dev Moves `BRIDGE_MINTER_ROLE` and the minter's fee exemption to `newBridgeMinter`, or clears
    ///      both when it is zero. The exemption stays with an outgoing minter that is also the treasury.
    function _replaceBridgeMinter(address newBridgeMinter) private {
        address previousBridgeMinter = _bridgeMinter;
        if (previousBridgeMinter != address(0)) {
            _revokeRole(BRIDGE_MINTER_ROLE, previousBridgeMinter);
            if (previousBridgeMinter != _treasury) _revokeRole(FEE_EXEMPT_ROLE, previousBridgeMinter);
        }
        if (newBridgeMinter != address(0)) {
            _grantRole(BRIDGE_MINTER_ROLE, newBridgeMinter);
            _grantRole(FEE_EXEMPT_ROLE, newBridgeMinter);
        }

        _bridgeMinter = newBridgeMinter;
        emit BridgeMinterUpdated(previousBridgeMinter, newBridgeMinter);
    }

    /// @notice Largest gross amount one bridge mint may carry.
    function getMaxBridgeMintAmount() external view returns (uint256) {
        return _maxBridgeMintAmount;
    }

    /// @notice Lower the per-mint bridge limit, immediately. Raising goes through
    ///         `proposeMaxBridgeMintAmount`. Also cancels any pending raise.
    /// @dev The limit caps a single mint, not the total: a compromised bridge can split a large mint
    ///      into many calls, so `pauseBridge` is the control for that. Lowering it strands transfers
    ///      already burned above the new limit until it is raised again, so drain in-flight transfers
    ///      first.
    /// @param newLimit New limit in base units; must be non-zero and not above the current limit.
    function setMaxBridgeMintAmount(uint256 newLimit) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (newLimit == 0) revert InvalidBridgeMintLimit(newLimit);
        uint256 previousLimit = _maxBridgeMintAmount;
        if (newLimit > previousLimit) revert BridgeMintLimitIncreaseRequiresProposal(newLimit, previousLimit);

        if (_isLive(_pendingMaxBridgeMintAmountReadyAt, _pendingMaxBridgeMintAmountEpoch)) {
            emit MaxBridgeMintAmountProposalCancelled(_pendingMaxBridgeMintAmount);
        }
        _deletePendingMaxBridgeMintAmount();
        _maxBridgeMintAmount = newLimit;
        emit MaxBridgeMintAmountUpdated(previousLimit, newLimit);
    }

    /// @notice Propose a higher per-mint bridge limit, activatable after `CONFIG_DELAY`. Replaces any
    ///         pending proposal and restarts the clock.
    /// @param newLimit Above the current limit and at most `MAX_SUPPLY`.
    function proposeMaxBridgeMintAmount(uint256 newLimit) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (newLimit <= _maxBridgeMintAmount || newLimit > MAX_SUPPLY) revert InvalidBridgeMintLimit(newLimit);
        if (_isLive(_pendingMaxBridgeMintAmountReadyAt, _pendingMaxBridgeMintAmountEpoch)) {
            emit MaxBridgeMintAmountProposalCancelled(_pendingMaxBridgeMintAmount);
        }

        uint48 readyAt = uint48(block.timestamp) + CONFIG_DELAY;
        _pendingMaxBridgeMintAmount = newLimit;
        _pendingMaxBridgeMintAmountReadyAt = readyAt;
        _pendingMaxBridgeMintAmountEpoch = _proposalEpoch;
        emit MaxBridgeMintAmountProposed(newLimit, readyAt);
    }

    /// @notice Cancel the pending limit raise. Administrator or emergency pauser.
    function cancelMaxBridgeMintAmountProposal() external onlyCanceller {
        if (!_isLive(_pendingMaxBridgeMintAmountReadyAt, _pendingMaxBridgeMintAmountEpoch)) {
            revert NoPendingMaxBridgeMintAmount();
        }
        emit MaxBridgeMintAmountProposalCancelled(_pendingMaxBridgeMintAmount);
        _deletePendingMaxBridgeMintAmount();
    }

    /// @notice Apply the proposed limit raise. Anyone may call this once the proposal is ready.
    function activateMaxBridgeMintAmount() external {
        uint48 readyAt = _pendingMaxBridgeMintAmountReadyAt;
        if (!_isCurrent(readyAt, _pendingMaxBridgeMintAmountEpoch)) revert NoPendingMaxBridgeMintAmount();
        _checkActivationWindow(readyAt);

        uint256 newLimit = _pendingMaxBridgeMintAmount;
        uint256 previousLimit = _maxBridgeMintAmount;
        _deletePendingMaxBridgeMintAmount();
        _maxBridgeMintAmount = newLimit;
        emit MaxBridgeMintAmountUpdated(previousLimit, newLimit);
    }

    /// @notice The proposed limit raise and its activation window; all zero when none is pending.
    function getPendingMaxBridgeMintAmount()
        external
        view
        returns (uint256 newLimit, uint48 readyAt, uint48 expiresAt)
    {
        readyAt = _pendingMaxBridgeMintAmountReadyAt;
        if (!_isLive(readyAt, _pendingMaxBridgeMintAmountEpoch)) return (0, 0, 0);
        return (_pendingMaxBridgeMintAmount, readyAt, readyAt + PROPOSAL_WINDOW);
    }

    function _deletePendingMaxBridgeMintAmount() private {
        delete _pendingMaxBridgeMintAmount;
        delete _pendingMaxBridgeMintAmountReadyAt;
        delete _pendingMaxBridgeMintAmountEpoch;
    }

    // ------------------------------------------------------------------------
    // BRIDGE MINT
    // ------------------------------------------------------------------------

    /// @notice Mint tokens for a transfer whose source-chain burn the bridge has verified. The bridge
    ///         fee, if any, is minted to the treasury and the rest to the recipient.
    /// @dev Bridge only. Each transfer ID and each source burn can be minted once. The source chain
    ///      must be registered, the gross amount must be within the per-mint limit, and the recipient
    ///      must receive at least `minimumRecipientAmount`. The token cannot see the source chain; it
    ///      trusts the bridge, which requires both validator groups to sign.
    /// @param transferId Bridge transfer ID, shared by both bridges.
    /// @param sourceChainId Chain the tokens were burned on.
    /// @param sourceBurnReference Burn transaction ID; see `ChainTypes`.
    /// @param sourceBurnIndex Position of the burn in that transaction; see `ChainTypes`.
    /// @param recipient Receives the net amount.
    /// @param grossAmount Amount burned on the source chain.
    /// @param minimumRecipientAmount Least the recipient accepts after the fee; reverts below it.
    /// @return recipientAmount Amount minted to the recipient.
    /// @return feeAmount Amount minted to the treasury.
    function mintForBridge(
        bytes32 transferId,
        uint64 sourceChainId,
        bytes32 sourceBurnReference,
        uint32 sourceBurnIndex,
        address recipient,
        uint128 grossAmount,
        uint128 minimumRecipientAmount
    )
        external
        onlyRole(BRIDGE_MINTER_ROLE)
        nonZeroAddress(recipient)
        returns (uint128 recipientAmount, uint128 feeAmount)
    {
        if (_bridgePaused) revert BridgeMintingPaused();
        // Minting to the token itself would strand a completed transfer until someone recovered it.
        if (recipient == address(this)) revert InvalidAddress();
        if (grossAmount == 0) revert InvalidAmount();
        if (grossAmount > _maxBridgeMintAmount) {
            revert BridgeMintAmountTooHigh(grossAmount, _maxBridgeMintAmount);
        }
        if (transferId == bytes32(0) || sourceBurnReference == bytes32(0)) revert InvalidBridgeMintEvidence();
        // Also rejects zero and this chain's own ID, which can never be registered.
        if (_chainTypes[sourceChainId] == ChainTypes.UNREGISTERED) revert ChainNotRegistered(sourceChainId);
        if (_bridgeMintRecords[transferId].sourceBurnReference != bytes32(0)) {
            revert BridgeTransferAlreadyMinted(transferId);
        }

        bytes32 sourceBurnId = computeSourceBurnId(sourceChainId, sourceBurnReference, sourceBurnIndex);
        bytes32 existingTransferId = bridgeMintTransferIdsBySourceBurn[sourceBurnId];
        if (existingTransferId != bytes32(0)) {
            revert SourceBurnAlreadyMinted(sourceBurnId, existingTransferId);
        }

        // Fee-exempt recipients (including the treasury) pay no bridge fee.
        if (_bridgeFeeBps != 0 && _treasury != address(0) && !hasRole(FEE_EXEMPT_ROLE, recipient)) {
            // Cannot overflow: grossAmount <= MAX_SUPPLY and the fee <= MAX_FEE_BPS, checked in the constructor.
            feeAmount = grossAmount * _bridgeFeeBps / BPS_DENOMINATOR;
        }
        recipientAmount = grossAmount - feeAmount;
        if (recipientAmount < minimumRecipientAmount) {
            revert MinimumRecipientAmountNotMet(recipientAmount, minimumRecipientAmount);
        }

        _bridgeMintRecords[transferId] = BridgeMintRecord({
            sourceChainId: sourceChainId,
            sourceBurnIndex: sourceBurnIndex,
            recipient: recipient,
            sourceBurnReference: sourceBurnReference,
            grossAmount: grossAmount,
            recipientAmount: recipientAmount
        });
        bridgeMintTransferIdsBySourceBurn[sourceBurnId] = transferId;

        _mint(recipient, recipientAmount);
        if (feeAmount != 0) {
            _mint(_treasury, feeAmount);
            // A mint never emits `TransferFeeCollected`, so the bridge fee gets its own event.
            emit BridgeFeeCollected(transferId, recipient, _treasury, grossAmount, feeAmount);
        }

        emit BridgeMint(
            transferId, sourceChainId, sourceBurnReference, sourceBurnIndex, recipient, grossAmount, recipientAmount
        );
    }

    // ------------------------------------------------------------------------
    // BURN
    // ------------------------------------------------------------------------

    /// @notice Burn the bridge's escrowed tokens for an outbound transfer and log where they are going.
    /// @dev Bridge only, so no one else can log a fake bridge burn. Works while bridge minting is
    ///      paused (a burn cannot inflate supply); refuses an unregistered destination, so tokens are
    ///      never destroyed toward a chain that could not mint them. Together, `GenesisMint`,
    ///      `BridgeMint` and `BridgeBurn` account for all supply changes except holder burns.
    /// @param transferId Bridge transfer ID, shared by both bridges.
    /// @param destinationChainId Chain the tokens will be minted on.
    /// @param amount Amount to burn from the bridge's own balance.
    function burnForBridge(bytes32 transferId, uint64 destinationChainId, uint128 amount)
        external
        onlyRole(BRIDGE_MINTER_ROLE)
    {
        if (transferId == bytes32(0)) revert InvalidBridgeBurnEvidence();
        if (amount == 0) revert InvalidAmount();
        if (_chainTypes[destinationChainId] == ChainTypes.UNREGISTERED) revert ChainNotRegistered(destinationChainId);
        _burn(msg.sender, amount);
        emit BridgeBurn(transferId, msg.sender, destinationChainId, amount);
    }

    // ------------------------------------------------------------------------
    // CHAIN REGISTRY
    // ------------------------------------------------------------------------

    /// @notice Propose a counterpart chain that bridge mints may come from and bridge burns may go to,
    ///         activatable after `CONFIG_DELAY`. A registration is permanent and its type cannot change.
    /// @dev Use the EIP-155 ID for EVM chains; for others choose an ID above 2**32 that can never clash
    ///      with an EVM chain. Cancel a mistaken proposal before it is ready, because from then on
    ///      anyone can activate it.
    /// @param chainId Chain ID; not zero and not this chain.
    /// @param chainType Account layout on that chain: `ChainTypes.EVM`, `RAW32` or `TAGGED20`.
    function proposeChain(uint64 chainId, uint8 chainType) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (chainId == 0 || uint256(chainId) == block.chainid) revert InvalidChainId(chainId);
        if (!ChainTypes.isKnown(chainType)) revert InvalidChainType(chainType);
        if (_chainTypes[chainId] != ChainTypes.UNREGISTERED) revert ChainAlreadyRegistered(chainId);
        PendingChain memory existing = _pendingChains[chainId];
        if (_isLive(existing.readyAt, existing.epoch)) revert ChainAlreadyProposed(chainId);

        uint48 readyAt = uint48(block.timestamp) + CONFIG_DELAY;
        _pendingChains[chainId] = PendingChain({chainType: chainType, readyAt: readyAt, epoch: _proposalEpoch});
        emit ChainProposed(chainId, chainType, readyAt);
    }

    /// @notice Cancel a pending chain proposal. Administrator or emergency pauser.
    function cancelChainProposal(uint64 chainId) external onlyCanceller {
        PendingChain memory pending = _pendingChains[chainId];
        if (!_isLive(pending.readyAt, pending.epoch)) revert NoPendingChain(chainId);
        delete _pendingChains[chainId];
        emit ChainProposalCancelled(chainId);
    }

    /// @notice Register the proposed chain, permanently. Anyone may call this once the proposal is ready.
    function activateChain(uint64 chainId) external {
        PendingChain memory pending = _pendingChains[chainId];
        if (!_isCurrent(pending.readyAt, pending.epoch)) revert NoPendingChain(chainId);
        _checkActivationWindow(pending.readyAt);

        delete _pendingChains[chainId];
        _chainTypes[chainId] = pending.chainType;
        emit ChainRegistered(chainId, pending.chainType);
    }

    /// @notice A pending chain proposal and its activation window; all zero when none is pending.
    function getPendingChain(uint64 chainId)
        external
        view
        returns (uint8 chainType, uint48 readyAt, uint48 expiresAt)
    {
        PendingChain memory pending = _pendingChains[chainId];
        if (!_isLive(pending.readyAt, pending.epoch)) return (0, 0, 0);
        return (pending.chainType, pending.readyAt, pending.readyAt + PROPOSAL_WINDOW);
    }

    /// @notice A registered chain's `ChainTypes` layout; zero if not registered.
    function getChainType(uint64 chainId) external view returns (uint8) {
        return _chainTypes[chainId];
    }

    // ------------------------------------------------------------------------
    // BRIDGE PAUSE
    // ------------------------------------------------------------------------

    /// @notice Pause bridge minting. Transfers, burns and outbound bridge burns continue.
    /// @dev Held by an emergency Safe so it can act immediately. Only the administrator can unpause,
    ///      so a compromised pauser can stop bridge minting but not restart it.
    function pauseBridge() external onlyRole(BRIDGE_MINTER_PAUSE_ROLE) {
        if (!_bridgePaused) {
            _bridgePaused = true;
            emit BridgePaused(msg.sender);
        }
    }

    /// @notice Resume bridge minting. Administrator only.
    function unpauseBridge() external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (_bridgePaused) {
            _bridgePaused = false;
            emit BridgeUnpaused(msg.sender);
        }
    }

    /// @notice Whether bridge minting is paused.
    function isBridgePaused() external view returns (bool) {
        return _bridgePaused;
    }

    // ------------------------------------------------------------------------
    // RECOVER
    // ------------------------------------------------------------------------

    /// @notice Return ERC-20 tokens (including XFN) that were sent to this contract by mistake.
    /// @dev Requires both `RECOVERY_ROLE` and `FEE_EXEMPT_ROLE`. Moves only tokens held by this
    ///      contract, never anyone else's. Recovering XFN charges no fee.
    function recoverERC20(IERC20 token, address recipient, uint256 amount)
        external
        onlyRole(RECOVERY_ROLE)
        onlyRole(FEE_EXEMPT_ROLE)
        nonZeroAddress(address(token))
        nonZeroAddress(recipient)
        nonReentrant
    {
        if (amount == 0) revert InvalidAmount();
        // Sending to the token itself would move nothing yet still log a recovery.
        if (recipient == address(this)) revert InvalidAddress();

        if (address(token) == address(this)) {
            // Skips this contract's fee logic; balances are updated by the ERC-20 base directly.
            super._update(address(this), recipient, amount);
        } else {
            token.safeTransfer(recipient, amount);
        }
        emit RecoveredERC20(address(token), recipient, amount);
    }

    // ------------------------------------------------------------------------
    // TREASURY
    // ------------------------------------------------------------------------

    /// @notice The account that receives fees.
    function getTreasury() external view returns (address) {
        return _treasury;
    }

    /// @notice Set the account that receives fees, or zero to remove it (only while both fees are zero).
    /// @dev The treasury is made fee-exempt and the previous one loses the exemption (unless it is
    ///      also the bridge minter). An account holding `RECOVERY_ROLE` cannot be the treasury.
    function setTreasury(address newTreasury) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (newTreasury == address(this)) revert InvalidAddress();
        if (newTreasury != address(0) && hasRole(RECOVERY_ROLE, newTreasury)) {
            revert TreasuryCannotHoldRecoveryRole(newTreasury);
        }
        if (newTreasury == address(0) && (_transferFeeBps != 0 || _bridgeFeeBps != 0)) {
            revert TreasuryRequiredForNonZeroFees();
        }

        address previousTreasury = _treasury;
        if (previousTreasury != address(0) && previousTreasury != _bridgeMinter) {
            _revokeRole(FEE_EXEMPT_ROLE, previousTreasury);
        }

        _treasury = newTreasury;
        if (newTreasury != address(0)) _grantRole(FEE_EXEMPT_ROLE, newTreasury);

        emit TreasuryUpdated(previousTreasury, newTreasury);
    }

    // ------------------------------------------------------------------------
    // FEES
    // ------------------------------------------------------------------------

    /// @notice Transfer fee in basis points (100 = 1%).
    function getTransferFee() external view returns (uint256) {
        return _transferFeeBps;
    }

    /// @notice Bridge-mint fee in basis points (100 = 1%).
    function getBridgeFee() external view returns (uint256) {
        return _bridgeFeeBps;
    }

    /// @notice Set the fee on ordinary transfers, in basis points (100 = 1%, at most 200 = 2%).
    /// @dev Taken from the amount sent and rounded down. Not charged when either party is fee-exempt.
    ///      A non-zero fee requires a treasury.
    function setTransferFee(uint256 newFeeBps) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (newFeeBps > MAX_FEE_BPS) {
            revert FeeTooHigh(newFeeBps, MAX_FEE_BPS);
        }
        if (newFeeBps != 0 && _treasury == address(0)) revert TreasuryRequiredForNonZeroFees();

        uint16 previousFeeBps = _transferFeeBps;
        _transferFeeBps = uint16(newFeeBps);
        emit TransferFeeUpdated(previousFeeBps, _transferFeeBps);
    }

    /// @notice Set the fee on bridge mints, in basis points (100 = 1%, at most 200 = 2%).
    /// @dev Taken from the minted amount and rounded down. A non-zero fee requires a treasury.
    function setBridgeFee(uint256 newFeeBps) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (newFeeBps > MAX_FEE_BPS) {
            revert FeeTooHigh(newFeeBps, MAX_FEE_BPS);
        }
        if (newFeeBps != 0 && _treasury == address(0)) revert TreasuryRequiredForNonZeroFees();

        uint16 previousFeeBps = _bridgeFeeBps;
        _bridgeFeeBps = uint16(newFeeBps);
        emit BridgeFeeUpdated(previousFeeBps, _bridgeFeeBps);
    }

    // ------------------------------------------------------------------------
    // INTERNAL
    // ------------------------------------------------------------------------

    /// @dev The transfer-fee rule, shared by `_update` and `quoteTransfer` so they always agree. Mints
    ///      and burns pay nothing; otherwise the fee applies unless either party is fee-exempt.
    /// @return feeAmount Fee owed, rounded down; zero when none applies.
    /// @return treasury The treasury, or zero for a mint or burn. Branch on `feeAmount`, not on this.
    function _transferFeeFor(address from, address to, uint256 value)
        private
        view
        returns (uint256 feeAmount, address treasury)
    {
        if (from == address(0) || to == address(0)) return (0, address(0));

        uint256 feeBps = _transferFeeBps;
        treasury = _treasury;
        if (feeBps != 0 && treasury != address(0) && !hasRole(FEE_EXEMPT_ROLE, from) && !hasRole(FEE_EXEMPT_ROLE, to)) {
            feeAmount = value * feeBps / BPS_DENOMINATOR;
        }
    }

    /// @dev Adds the supply cap on mints and the transfer fee to the ERC-20 base.
    function _update(address from, address to, uint256 value) internal override {
        if (from == address(0)) {
            uint256 requestedSupply = totalSupply() + value;
            if (requestedSupply > MAX_SUPPLY) revert CapExceeded(requestedSupply, MAX_SUPPLY);
        }

        (uint256 feeAmount, address treasury) = _transferFeeFor(from, to, value);
        if (feeAmount != 0) {
            super._update(from, treasury, feeAmount);
            super._update(from, to, value - feeAmount);
            // Safe casts: value <= MAX_SUPPLY (2e15), far below 2**128.
            emit TransferFeeCollected(from, to, treasury, uint128(value), uint128(feeAmount));
        } else {
            super._update(from, to, value);
        }
    }
}
