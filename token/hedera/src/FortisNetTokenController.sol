// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {AccessControlDefaultAdminRules} from
    "@openzeppelin/contracts/access/extensions/AccessControlDefaultAdminRules.sol";
import {EIP7702Utils} from "@openzeppelin/contracts/account/utils/EIP7702Utils.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Address} from "@openzeppelin/contracts/utils/Address.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {HederaResponseCodes} from "hiero-contracts/common/HederaResponseCodes.sol";
import {IHederaTokenService} from "hiero-contracts/token-service/IHederaTokenService.sol";
import {ChainTypes} from "xfn-evm/ChainTypes.sol";

/// @title FortisNet Token controller for Hedera
/// @notice Creates XFN as a native Hedera Token Service (HTS) token and is the only account able to
///         change its supply. Holders use the HTS token at `token()`, not this contract: it has a
///         Hedera token ID, native transfers, and an ERC-20 interface.
/// @dev The token is created without KYC, freeze, wipe, pause, metadata or fee-schedule keys, and HTS
///      keys absent at creation can never be added. So nobody can freeze, seize or pause it, and it can
///      never charge a fee on transfers. Its supply key is this contract's `contractId` key: it works
///      only while this contract's own code runs, and, unlike `delegatableContractId`, not through a
///      delegatecall. The contract is not upgradeable, so its code is the complete list of what that
///      key can do.
///
///      The token may be created with an admin key: the deployer's own. It is there to set the
///      token's metadata field, which a contract cannot set, and to repair the token should this
///      contract prove faulty. It is outside this contract and stronger than it: its holder can
///      rename or delete the token, move its treasury and replace the supply key, and so mint
///      without this contract, though never above the cap. It can be moved to a multisig and
///      removed for good with native Hedera transactions; once removed, it can never be set again
///      and what the paragraph above says holds for everything. Read the token's `admin_key` on a
///      mirror node to see which of the two it is.
///
///      A repair moves the token's treasury and supply key to a new contract in one native token
///      update, signed by the admin key and by the new contract. A contract made by an EVM transaction
///      has no key to sign with, so the new one is created natively with a key of its own, which is
///      removed afterwards. This contract then fails every mint and burn with `HtsCallFailed`; its
///      records of bridge mints stay readable, and a successor must consult them.
///
///      HTS mints to, and burns from, the token's treasury account only. This contract is that
///      account; it holds XFN only within a transaction, so any balance at rest was sent by mistake.
///      "Treasury" in function names below means the fee recipient, as in the EVM token.
/// @custom:website https://fortisnet.io
/// @custom:contact support@fortisnet.io
/// @custom:security-contact security@fortisnet.io
/// @custom:version 1.0.0
contract FortisNetTokenController is AccessControlDefaultAdminRules, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @dev A proposed counterpart chain.
    struct PendingChain {
        uint8 chainType;
        /// @dev Earliest activation time; zero when nothing is pending.
        uint48 readyAt;
        /// @dev Administrator epoch it was proposed in; void in any other.
        uint64 epoch;
    }

    /// @dev What a bridge mint settled, indexed by transfer ID. Same layout as on EVM chains.
    struct BridgeMintRecord {
        uint64 sourceChainId;
        uint32 sourceBurnIndex;
        address recipient;
        bytes32 sourceBurnReference;
        uint128 grossAmount;
        uint128 recipientAmount;
    }

    // ------------------------------------------------------------------------
    // CONSTANTS
    // ------------------------------------------------------------------------

    /// @dev The HTS system contract.
    address private constant HTS = address(0x167);
    /// @dev HTS key-type bit 4 is the supply key.
    uint256 private constant SUPPLY_KEY = 1 << 4;
    /// @dev HTS key-type bit 0 is the admin key. No key but these two is set, so no other can ever be.
    uint256 private constant ADMIN_KEY = 1 << 0;
    /// @dev Where the token's metadata is published, as HIP-405 asks: its description and logos.
    ///      Permanent once the token has no admin key.
    string private constant METADATA_URL = "https://token.fortisnet.io/hedera";
    int64 private constant AUTO_RENEW_PERIOD = 90 days;

    /// @dev Initial wait for an administrator handover. The administrator can change it later.
    uint48 public constant ADMIN_DELAY = 2 days;
    /// @dev Fixed wait before a proposal can be activated. Not adjustable by any role.
    uint48 public constant CONFIG_DELAY = 2 days;
    /// @dev How long a proposal stays activatable once ready; after that it expires.
    uint48 public constant PROPOSAL_WINDOW = 7 days;
    uint8 public constant TOKEN_DECIMALS = 6;
    /// @dev Supply cap on Hedera: 2,000,000,000 XFN. The network itself enforces it (FINITE supply).
    uint256 public constant MAX_SUPPLY = 2_000_000_000 * 10 ** TOKEN_DECIMALS;
    /// @dev Initial per-mint bridge limit: 1,000,000 XFN.
    uint256 public constant DEFAULT_MAX_BRIDGE_MINT_AMOUNT = 1_000_000 * 10 ** TOKEN_DECIMALS;
    /// @dev 10,000 basis points = 100%.
    uint128 public constant BPS_DENOMINATOR = 10_000;
    /// @dev Ceiling of the bridge fee: 200 basis points (2%). Cannot be raised.
    uint256 public constant MAX_FEE_BPS = 200;

    // ------------------------------------------------------------------------
    // ROLES
    // ------------------------------------------------------------------------
    // The constructor grants every role below except BRIDGE_MINTER_ROLE to the administrator. Move
    // BRIDGE_MINTER_PAUSE_ROLE to an emergency multisig right after deployment: a pause held by a
    // Timelock waits out its delay.
    bytes32 public constant BRIDGE_MINTER_PAUSE_ROLE = keccak256("BRIDGE_MINTER_PAUSE_ROLE");
    bytes32 public constant BRIDGE_MINTER_ROLE = keccak256("BRIDGE_MINTER_ROLE");
    bytes32 public constant RECOVERY_ROLE = keccak256("RECOVERY_ROLE");

    // ------------------------------------------------------------------------
    // STORAGE
    // ------------------------------------------------------------------------

    /// @notice The native XFN token.
    address public immutable token;

    /// @notice Account the genesis supply goes to: the administrator named at deployment.
    address public immutable genesisRecipient;

    /// @notice Genesis supply not minted yet, in base units; zero once `mintGenesis` has run.
    uint256 public pendingGenesisSupply;

    uint16 private _bridgeFeeBps;
    uint16 private _pendingBridgeFeeBps;
    uint48 private _pendingBridgeFeeReadyAt;
    uint64 private _pendingBridgeFeeEpoch;
    /// @dev Receives the bridge fee.
    address private _treasury;
    bool private _bridgePaused;

    /// @dev The only holder of `BRIDGE_MINTER_ROLE`; zero when none.
    address private _bridgeMinter;
    address private _pendingBridgeMinter;
    uint48 private _pendingBridgeMinterReadyAt;
    uint64 private _pendingBridgeMinterEpoch;

    uint256 private _pendingMaxBridgeMintAmount;
    uint48 private _pendingMaxBridgeMintAmountReadyAt;
    uint64 private _pendingMaxBridgeMintAmountEpoch;

    /// @dev Incremented on every administrator handover or renounce, voiding pending proposals.
    uint64 private _proposalEpoch;

    /// @dev Largest gross amount one `mintForBridge` call may mint.
    uint256 private _maxBridgeMintAmount;

    mapping(bytes32 transferId => BridgeMintRecord) private _bridgeMintRecords;

    /// @notice Transfer ID that already minted a given source burn (see `computeSourceBurnId`).
    mapping(bytes32 sourceBurnId => bytes32 transferId) public bridgeMintTransferIdsBySourceBurn;

    /// @dev Registered counterpart chains and their `ChainTypes` layout; zero means not registered.
    mapping(uint64 chainId => uint8 chainType) private _chainTypes;

    mapping(uint64 chainId => PendingChain) private _pendingChains;

    // ------------------------------------------------------------------------
    // ERRORS
    // ------------------------------------------------------------------------

    error AdminCannotBeBridgeMinter(address account);
    error BridgeMinterMustBeContract(address account);
    error BridgeMinterMustNotBeDelegatedEOA(address account);
    error BridgeFeeIncreaseRequiresProposal(uint256 requestedFeeBps, uint256 currentFeeBps);
    error BridgeMinterRoleManagedBySetter();
    error BridgeMinterUnchanged();
    error BridgeMintingPaused();
    error BridgeMintAmountTooHigh(uint256 requestedAmount, uint256 maximumAmount);
    error BridgeMintLimitIncreaseRequiresProposal(uint256 requestedLimit, uint256 currentLimit);
    error BridgeTransferAlreadyMinted(bytes32 transferId);
    error CapExceeded(uint256 requestedSupply, uint256 maxSupply);
    error ChainAlreadyProposed(uint64 chainId);
    error ChainAlreadyRegistered(uint64 chainId);
    error ChainNotRegistered(uint64 chainId);
    error FeeTooHigh(uint256 requestedFeeBps, uint256 maximumFeeBps);
    error GenesisAlreadyMinted();
    /// @dev `responseCode` is a `HederaResponseCodes` value, e.g. 184 when an account is not
    ///      associated with the token and 292 when the caller has not approved this contract.
    error HtsCallFailed(bytes4 selector, int64 responseCode);
    error InvalidAddress();
    error InvalidAmount();
    error InvalidBridgeBurnEvidence();
    error InvalidBridgeFee(uint256 requestedFeeBps);
    error InvalidBridgeMintEvidence();
    error InvalidBridgeMintLimit(uint256 requestedLimit);
    error InvalidChainId(uint64 chainId);
    error InvalidChainType(uint8 chainType);
    error InvalidTokenAdminKey();
    error MinimumRecipientAmountNotMet(uint256 recipientAmount, uint256 minimumRecipientAmount);
    error NoPendingBridgeFee();
    error NoPendingBridgeMinter();
    error NoPendingChain(uint64 chainId);
    error NoPendingMaxBridgeMintAmount();
    error ProposalExpired(uint48 expiredAt);
    error ProposalNotReady(uint48 readyAt);
    error SourceBurnAlreadyMinted(bytes32 sourceBurnId, bytes32 transferId);
    error TreasuryRequiredForNonZeroFees();

    // ------------------------------------------------------------------------
    // EVENTS
    // ------------------------------------------------------------------------

    event TokenCreated(address indexed token);
    event GenesisMint(address indexed recipient, uint256 amount);
    event HolderBurn(address indexed account, uint256 amount);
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
    event BridgeFeeProposed(uint16 newFeeBps, uint48 readyAt);
    event BridgeFeeProposalCancelled(uint16 newFeeBps);
    event BridgeFeeUpdated(uint16 previousFeeBps, uint16 newFeeBps);
    event BridgePaused(address indexed account);
    event BridgeUnpaused(address indexed account);
    event BridgeMinterUpdated(address indexed previousBridgeMinter, address indexed newBridgeMinter);
    event BridgeMinterProposed(address indexed candidate, uint48 readyAt);
    event BridgeMinterProposalCancelled(address indexed candidate);
    event MaxBridgeMintAmountProposed(uint256 newLimit, uint48 readyAt);
    event MaxBridgeMintAmountProposalCancelled(uint256 newLimit);
    event MaxBridgeMintAmountUpdated(uint256 previousLimit, uint256 newLimit);
    event ProposalsInvalidated(uint64 newEpoch);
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
    event RecoveredHbar(address indexed recipient, uint256 tinybars);
    event TreasuryUpdated(address indexed previousTreasury, address indexed newTreasury);

    // ------------------------------------------------------------------------
    // MODIFIERS
    // ------------------------------------------------------------------------

    /// @dev The administrator or the emergency pauser. Cancelling only removes authority that was
    ///      never granted, so the pauser may do it too, without waiting out a Timelock.
    modifier onlyCanceller() {
        if (!hasRole(DEFAULT_ADMIN_ROLE, _msgSender()) && !hasRole(BRIDGE_MINTER_PAUSE_ROLE, _msgSender())) {
            revert AccessControlUnauthorizedAccount(_msgSender(), BRIDGE_MINTER_PAUSE_ROLE);
        }
        _;
    }

    // ------------------------------------------------------------------------
    // CONSTRUCTOR AND GENESIS
    // ------------------------------------------------------------------------

    /// @notice Creates the token. Send enough HBAR for the network's token-creation fee; what the
    ///         network does not take is returned to the deployer.
    /// @param admin Governance account (a TimelockController run by a multisig).
    /// @param initialSupply Genesis supply in base units, minted to `admin` by `mintGenesis`. Zero if
    ///        all supply on Hedera arrives through the bridge.
    /// @param tokenAdminKey The token's admin key: the deployer's compressed secp256k1 public key, 33
    ///        bytes. The network takes it only if the account that sends this deployment holds it.
    ///        Empty creates the token without an admin key, immutable from the start.
    constructor(address admin, uint256 initialSupply, bytes memory tokenAdminKey)
        payable
        AccessControlDefaultAdminRules(ADMIN_DELAY, admin)
    {
        if (initialSupply > MAX_SUPPLY) revert CapExceeded(initialSupply, MAX_SUPPLY);
        // 0x02 or 0x03, then the x coordinate.
        if (
            tokenAdminKey.length != 0
                && (tokenAdminKey.length != 33 || (tokenAdminKey[0] != 0x02 && tokenAdminKey[0] != 0x03))
        ) revert InvalidTokenAdminKey();

        genesisRecipient = admin;
        pendingGenesisSupply = initialSupply;
        _grantRole(BRIDGE_MINTER_PAUSE_ROLE, admin);
        _grantRole(RECOVERY_ROLE, admin);
        _maxBridgeMintAmount = DEFAULT_MAX_BRIDGE_MINT_AMOUNT;
        // Log the initial limit so the limit's history can be rebuilt from events alone.
        emit MaxBridgeMintAmountUpdated(0, DEFAULT_MAX_BRIDGE_MINT_AMOUNT);

        token = _createToken(tokenAdminKey);
        emit TokenCreated(token);

        uint256 change = address(this).balance;
        if (change != 0) Address.sendValue(payable(msg.sender), change);
    }

    /// @dev Supply starts at zero: `admin` cannot be associated with a token that does not exist yet.
    function _createToken(bytes memory tokenAdminKey) private returns (address created) {
        IHederaTokenService.HederaToken memory definition;
        definition.name = "FortisNet Token";
        definition.symbol = "XFN";
        definition.memo = METADATA_URL;
        definition.treasury = address(this);
        definition.tokenSupplyType = true; // FINITE
        definition.maxSupply = int64(uint64(MAX_SUPPLY));
        bool withAdminKey = tokenAdminKey.length != 0;
        definition.tokenKeys = new IHederaTokenService.TokenKey[](withAdminKey ? 2 : 1);
        definition.tokenKeys[0].keyType = SUPPLY_KEY;
        definition.tokenKeys[0].key.contractId = address(this);
        if (withAdminKey) {
            definition.tokenKeys[1].keyType = ADMIN_KEY;
            definition.tokenKeys[1].key.ECDSA_secp256k1 = tokenAdminKey;
        }
        definition.expiry.autoRenewAccount = address(this);
        definition.expiry.autoRenewPeriod = AUTO_RENEW_PERIOD;

        bytes memory result = _callHts(
            address(this).balance,
            abi.encodeCall(IHederaTokenService.createFungibleToken, (definition, 0, int32(uint32(TOKEN_DECIMALS))))
        );
        (, created) = abi.decode(result, (int64, address));
    }

    /// @notice Mint the genesis supply to `genesisRecipient`. Works once; anyone may call it, since
    ///         neither the amount nor the recipient can be changed.
    /// @dev The recipient must first be associated with the token, or have a free automatic slot.
    function mintGenesis() external nonReentrant {
        uint256 amount = pendingGenesisSupply;
        if (amount == 0) revert GenesisAlreadyMinted();
        pendingGenesisSupply = 0;
        _mintToSelf(amount);
        _sendToken(genesisRecipient, amount);
        emit GenesisMint(genesisRecipient, amount);
    }

    // ------------------------------------------------------------------------
    // ROLES
    // ------------------------------------------------------------------------

    /// @notice Grant a role. `BRIDGE_MINTER_ROLE` cannot be granted here; use the minter proposal.
    function grantRole(bytes32 role, address account) public override {
        if (role == BRIDGE_MINTER_ROLE) {
            _checkRole(getRoleAdmin(role));
            revert BridgeMinterRoleManagedBySetter();
        }
        super.grantRole(role, account);
    }

    /// @notice Revoke a role. `BRIDGE_MINTER_ROLE` cannot be revoked here; use `clearBridgeMinter`.
    function revokeRole(bytes32 role, address account) public override {
        if (role == BRIDGE_MINTER_ROLE) {
            _checkRole(getRoleAdmin(role));
            revert BridgeMinterRoleManagedBySetter();
        }
        super.revokeRole(role, account);
    }

    /// @notice Renounce one of your roles, with the same exception as `revokeRole`. When the
    ///         administrator renounces, all pending proposals are voided.
    function renounceRole(bytes32 role, address account) public override {
        if (role == BRIDGE_MINTER_ROLE) {
            if (account != _msgSender()) revert AccessControlBadConfirmation();
            revert BridgeMinterRoleManagedBySetter();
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

    /// @dev On handover, removes the outgoing administrator's pause and recovery roles and voids its
    ///      pending proposals. Nothing is granted to the successor.
    function _acceptDefaultAdminTransfer() internal override {
        address outgoing = defaultAdmin();
        (address incoming,) = pendingDefaultAdmin();
        super._acceptDefaultAdminTransfer();
        if (outgoing == incoming) return;

        _revokeRole(BRIDGE_MINTER_PAUSE_ROLE, outgoing);
        _revokeRole(RECOVERY_ROLE, outgoing);
        _invalidateProposals();
    }

    // ------------------------------------------------------------------------
    // BRIDGE MINTER
    // ------------------------------------------------------------------------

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
    /// @dev Review the candidate's code during the delay; it is checked for code only at activation.
    function proposeBridgeMinter(address candidate) external onlyRole(DEFAULT_ADMIN_ROLE) {
        // The token address also has code, but could never call back in.
        if (candidate == address(0) || candidate == address(this) || candidate == token) revert InvalidAddress();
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
    function activateBridgeMinter() external {
        uint48 readyAt = _pendingBridgeMinterReadyAt;
        if (!_isCurrent(readyAt, _pendingBridgeMinterEpoch)) revert NoPendingBridgeMinter();
        _checkActivationWindow(readyAt);
        address candidate = _pendingBridgeMinter;

        _checkBridgeMinterSeparation(candidate);
        if (candidate.code.length == 0) revert BridgeMinterMustBeContract(candidate);
        // EIP-7702 is not active on Hedera yet, but HIP-1340 has approved it.
        if (EIP7702Utils.fetchDelegate(candidate) != address(0)) revert BridgeMinterMustNotBeDelegatedEOA(candidate);

        _deletePendingBridgeMinter();
        _replaceBridgeMinter(candidate);
    }

    /// @notice Remove the bridge minter now, stopping bridge mints and burns. Also cancels any pending
    ///         minter proposal.
    /// @dev Transfers already burned toward the cleared bridge can only be minted if that same bridge
    ///      is appointed again, so drain the route first when retiring it on purpose.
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

    /// @dev Checked at proposal and again at activation.
    function _checkBridgeMinterSeparation(address candidate) private view {
        (address pendingAdmin,) = pendingDefaultAdmin();
        if (candidate == defaultAdmin() || candidate == pendingAdmin) revert AdminCannotBeBridgeMinter(candidate);
    }

    /// @dev Moves `BRIDGE_MINTER_ROLE`, or clears it when the new minter is zero.
    function _replaceBridgeMinter(address newBridgeMinter) private {
        address previousBridgeMinter = _bridgeMinter;
        if (previousBridgeMinter != address(0)) _revokeRole(BRIDGE_MINTER_ROLE, previousBridgeMinter);
        if (newBridgeMinter != address(0)) _grantRole(BRIDGE_MINTER_ROLE, newBridgeMinter);
        _bridgeMinter = newBridgeMinter;
        emit BridgeMinterUpdated(previousBridgeMinter, newBridgeMinter);
    }

    // ------------------------------------------------------------------------
    // PROPOSALS
    // ------------------------------------------------------------------------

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

    // ------------------------------------------------------------------------
    // BRIDGE MINT LIMIT
    // ------------------------------------------------------------------------

    /// @notice Largest gross amount one bridge mint may carry.
    function getMaxBridgeMintAmount() external view returns (uint256) {
        return _maxBridgeMintAmount;
    }

    /// @notice The largest gross amount `bridge` could mint in one call right now: the per-mint limit, or
    ///         zero while bridge minting is paused or `bridge` is not the bridge minter.
    /// @dev A bridge asks this before it accepts a transfer, so that nothing is burned on the source
    ///      chain for a mint that is closed here.
    function mintableBy(address bridge) external view returns (uint256) {
        return _bridgePaused || bridge == address(0) || bridge != _bridgeMinter ? 0 : _maxBridgeMintAmount;
    }

    /// @notice Lower the per-mint bridge limit, immediately. Raising goes through
    ///         `proposeMaxBridgeMintAmount`. Also cancels any pending raise.
    /// @dev Caps a single mint, not the total; `pauseBridge` is the control for a compromised bridge.
    ///      Transfers already burned above the new limit wait until it is raised again.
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
    ///         fee, if any, goes to the treasury and the rest to the recipient.
    /// @dev Bridge only, with the EVM token's signature and checks. If the recipient cannot receive
    ///      the token (not associated and no free automatic slot), the call reverts with
    ///      `HtsCallFailed` and records nothing, so the same mint succeeds once they associate.
    /// @param transferId Bridge transfer ID, shared by both bridges.
    /// @param sourceChainId Chain the tokens were burned on.
    /// @param sourceBurnReference Burn transaction ID; see `ChainTypes`.
    /// @param sourceBurnIndex Position of the burn in that transaction; see `ChainTypes`.
    /// @param recipient Receives the net amount.
    /// @param grossAmount Amount burned on the source chain.
    /// @param minimumRecipientAmount Least the recipient accepts after the fee; reverts below it.
    /// @return recipientAmount Amount sent to the recipient.
    /// @return feeAmount Amount sent to the treasury.
    function mintForBridge(
        bytes32 transferId,
        uint64 sourceChainId,
        bytes32 sourceBurnReference,
        uint32 sourceBurnIndex,
        address recipient,
        uint128 grossAmount,
        uint128 minimumRecipientAmount
    ) external onlyRole(BRIDGE_MINTER_ROLE) nonReentrant returns (uint128 recipientAmount, uint128 feeAmount) {
        if (_bridgePaused) revert BridgeMintingPaused();
        if (recipient == address(0) || recipient == address(this) || recipient == token) revert InvalidAddress();
        if (grossAmount == 0) revert InvalidAmount();
        if (grossAmount > _maxBridgeMintAmount) revert BridgeMintAmountTooHigh(grossAmount, _maxBridgeMintAmount);
        if (transferId == bytes32(0) || sourceBurnReference == bytes32(0)) revert InvalidBridgeMintEvidence();
        // Also rejects zero and this chain's own ID, which can never be registered.
        if (_chainTypes[sourceChainId] == ChainTypes.UNREGISTERED) revert ChainNotRegistered(sourceChainId);
        if (_bridgeMintRecords[transferId].sourceBurnReference != bytes32(0)) {
            revert BridgeTransferAlreadyMinted(transferId);
        }

        bytes32 sourceBurnId = computeSourceBurnId(sourceChainId, sourceBurnReference, sourceBurnIndex);
        bytes32 existingTransferId = bridgeMintTransferIdsBySourceBurn[sourceBurnId];
        if (existingTransferId != bytes32(0)) revert SourceBurnAlreadyMinted(sourceBurnId, existingTransferId);

        address treasury = _treasury;
        // The treasury pays no fee to itself. A non-zero fee implies a treasury. Cannot overflow:
        // grossAmount is at most MAX_SUPPLY.
        if (_bridgeFeeBps != 0 && recipient != treasury) {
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

        _mintToSelf(grossAmount);
        _sendToken(recipient, recipientAmount);
        if (feeAmount != 0) {
            _sendToken(treasury, feeAmount);
            emit BridgeFeeCollected(transferId, recipient, treasury, grossAmount, feeAmount);
        }

        emit BridgeMint(
            transferId, sourceChainId, sourceBurnReference, sourceBurnIndex, recipient, grossAmount, recipientAmount
        );
    }

    /// @notice Whether a mint of `amount` to `recipient` would be delivered right now: 22 (SUCCESS), or
    ///         the `HederaResponseCodes` value it would fail with. Changes nothing.
    /// @dev Mints and transfers for real inside a call that always reverts, so every network rule
    ///      applies: association, supply cap, deleted accounts, and addresses that are not the account's
    ///      canonical one. A bridge calls this before the source burn, because a transfer whose recipient
    ///      can never be paid must be refused while it is still refundable. 21 (UNKNOWN) means the check
    ///      itself failed, for example for lack of gas. Anyone may call it, e.g. with `eth_call`.
    function checkDelivery(address recipient, uint256 amount) external nonReentrant returns (int64 responseCode) {
        return _checkDelivery(recipient, amount);
    }

    /// @dev Only for `_checkDelivery`. Always reverts, undoing the mint and the transfer.
    function simulateDelivery(address recipient, uint256 amount) external {
        if (msg.sender != address(this)) revert InvalidAddress();
        _mintToSelf(amount);
        _sendToken(recipient, amount);
        revert HtsCallFailed(bytes4(0), HederaResponseCodes.SUCCESS);
    }

    function _checkDelivery(address recipient, uint256 amount) private returns (int64 responseCode) {
        if (recipient == address(0) || recipient == address(this) || recipient == token) revert InvalidAddress();
        if (amount == 0 || amount > MAX_SUPPLY) revert InvalidAmount();
        try this.simulateDelivery(recipient, amount) {}
        catch (bytes memory reason) {
            // `HtsCallFailed(bytes4,int64)`: a 4-byte selector and two words, the code in the second.
            if (reason.length == 68 && bytes4(reason) == HtsCallFailed.selector) {
                assembly ("memory-safe") {
                    responseCode := mload(add(reason, 0x44))
                }
                return responseCode;
            }
        }
        return HederaResponseCodes.UNKNOWN;
    }

    /// @notice The record of a bridge mint; all zero for an unknown transfer ID.
    /// @dev The bridge fee charged is `grossAmount - recipientAmount`.
    function getBridgeMintRecords(bytes32 transferId) external view returns (BridgeMintRecord memory) {
        return _bridgeMintRecords[transferId];
    }

    /// @notice The replay key of a source burn, as used by `bridgeMintTransferIdsBySourceBurn`.
    function computeSourceBurnId(uint64 sourceChainId, bytes32 sourceBurnReference, uint32 sourceBurnIndex)
        public
        pure
        returns (bytes32 sourceBurnId)
    {
        return keccak256(abi.encode(sourceChainId, sourceBurnReference, sourceBurnIndex));
    }

    // ------------------------------------------------------------------------
    // BURN
    // ------------------------------------------------------------------------

    /// @notice Burn your own tokens. Approve this contract for `amount` on the token first.
    /// @dev HTS lets only the supply key burn, and only from the treasury account, so the tokens are
    ///      pulled here and burned in the same transaction.
    function burn(uint256 amount) external nonReentrant {
        if (amount == 0 || amount > MAX_SUPPLY) revert InvalidAmount();
        _burnFrom(msg.sender, amount);
        emit HolderBurn(msg.sender, amount);
    }

    /// @notice Burn the bridge's escrowed tokens for an outbound transfer and log where they are going.
    /// @dev Bridge only, and the bridge must have approved this contract for `amount` on the token.
    ///      Works while bridge minting is paused; refuses an unregistered destination, so tokens are
    ///      never destroyed toward a chain that could not mint them.
    function burnForBridge(bytes32 transferId, uint64 destinationChainId, uint128 amount)
        external
        onlyRole(BRIDGE_MINTER_ROLE)
        nonReentrant
    {
        if (transferId == bytes32(0)) revert InvalidBridgeBurnEvidence();
        if (amount == 0 || amount > MAX_SUPPLY) revert InvalidAmount();
        if (_chainTypes[destinationChainId] == ChainTypes.UNREGISTERED) revert ChainNotRegistered(destinationChainId);
        _burnFrom(msg.sender, amount);
        emit BridgeBurn(transferId, msg.sender, destinationChainId, amount);
    }

    // ------------------------------------------------------------------------
    // CHAIN REGISTRY
    // ------------------------------------------------------------------------

    /// @notice Propose a counterpart chain that bridge mints may come from and bridge burns may go to,
    ///         activatable after `CONFIG_DELAY`. A registration is permanent and its type cannot change.
    /// @dev Use the EIP-155 ID for EVM chains; for others choose an ID above 2**32. Cancel a mistaken
    ///      proposal before it is ready, because from then on anyone can activate it.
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
    /// @dev Only the administrator can unpause, so a compromised pauser cannot restart minting.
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

    /// @notice Return tokens (HTS or ERC-20, including XFN) sent to this contract by mistake.
    /// @dev Moves only tokens held by this contract, never anyone else's.
    function recoverERC20(IERC20 asset, address recipient, uint256 amount)
        external
        onlyRole(RECOVERY_ROLE)
        nonReentrant
    {
        if (address(asset) == address(0) || recipient == address(0) || recipient == address(this)) {
            revert InvalidAddress();
        }
        if (amount == 0) revert InvalidAmount();
        asset.safeTransfer(recipient, amount);
        emit RecoveredERC20(address(asset), recipient, amount);
    }

    /// @notice Return all HBAR held by this contract.
    /// @dev A native Hedera transfer can credit a contract without running its code, so having no
    ///      `receive` function does not keep HBAR out.
    function recoverHbar(address payable recipient) external onlyRole(RECOVERY_ROLE) nonReentrant {
        if (recipient == address(0) || recipient == address(this)) revert InvalidAddress();
        uint256 amount = address(this).balance;
        if (amount == 0) revert InvalidAmount();
        Address.sendValue(recipient, amount);
        emit RecoveredHbar(recipient, amount);
    }

    // ------------------------------------------------------------------------
    // TREASURY AND BRIDGE FEE
    // ------------------------------------------------------------------------

    /// @notice The account that receives the bridge fee.
    function getTreasury() external view returns (address) {
        return _treasury;
    }

    /// @notice Set the account that receives the bridge fee, or zero to remove it (only while the fee
    ///         is zero).
    /// @dev It must be, and stay, associated with the token: while a bridge fee is set, a treasury that
    ///      cannot receive XFN makes bridge mints revert until the fee or the treasury is changed.
    function setTreasury(address newTreasury) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (newTreasury == address(this) || newTreasury == token) revert InvalidAddress();
        if (newTreasury == address(0) && _bridgeFeeBps != 0) revert TreasuryRequiredForNonZeroFees();
        address previousTreasury = _treasury;
        _treasury = newTreasury;
        emit TreasuryUpdated(previousTreasury, newTreasury);
    }

    /// @notice Bridge-mint fee in basis points (100 = 1%).
    function getBridgeFee() external view returns (uint256) {
        return _bridgeFeeBps;
    }

    /// @notice Lower the fee on bridge mints, immediately. Raising goes through `proposeBridgeFee`.
    ///         Also cancels any pending raise.
    /// @dev Taken from the minted amount and rounded down.
    function setBridgeFee(uint256 newFeeBps) external onlyRole(DEFAULT_ADMIN_ROLE) {
        uint16 previousFeeBps = _bridgeFeeBps;
        if (newFeeBps > previousFeeBps) revert BridgeFeeIncreaseRequiresProposal(newFeeBps, previousFeeBps);

        if (_isLive(_pendingBridgeFeeReadyAt, _pendingBridgeFeeEpoch)) {
            emit BridgeFeeProposalCancelled(_pendingBridgeFeeBps);
        }
        _deletePendingBridgeFee();
        _bridgeFeeBps = uint16(newFeeBps);
        emit BridgeFeeUpdated(previousFeeBps, uint16(newFeeBps));
    }

    /// @notice Propose a higher fee on bridge mints, in basis points (at most 200 = 2%), activatable
    ///         after `CONFIG_DELAY`. Replaces any pending proposal and restarts the clock.
    /// @dev Not at once: the fee is taken when a transfer is minted, so a transfer on its way could
    ///      otherwise fall below the minimum its sender set. The delay is notice, not a promise: let
    ///      what is registered be minted before activating.
    function proposeBridgeFee(uint256 newFeeBps) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (newFeeBps > MAX_FEE_BPS) revert FeeTooHigh(newFeeBps, MAX_FEE_BPS);
        if (newFeeBps <= _bridgeFeeBps) revert InvalidBridgeFee(newFeeBps);
        if (_treasury == address(0)) revert TreasuryRequiredForNonZeroFees();
        if (_isLive(_pendingBridgeFeeReadyAt, _pendingBridgeFeeEpoch)) {
            emit BridgeFeeProposalCancelled(_pendingBridgeFeeBps);
        }

        uint48 readyAt = uint48(block.timestamp) + CONFIG_DELAY;
        _pendingBridgeFeeBps = uint16(newFeeBps);
        _pendingBridgeFeeReadyAt = readyAt;
        _pendingBridgeFeeEpoch = _proposalEpoch;
        emit BridgeFeeProposed(uint16(newFeeBps), readyAt);
    }

    /// @notice Cancel the pending fee raise. Administrator or emergency pauser.
    function cancelBridgeFeeProposal() external onlyCanceller {
        if (!_isLive(_pendingBridgeFeeReadyAt, _pendingBridgeFeeEpoch)) revert NoPendingBridgeFee();
        emit BridgeFeeProposalCancelled(_pendingBridgeFeeBps);
        _deletePendingBridgeFee();
    }

    /// @notice Apply the proposed fee raise. Anyone may call this once the proposal is ready.
    function activateBridgeFee() external {
        uint48 readyAt = _pendingBridgeFeeReadyAt;
        if (!_isCurrent(readyAt, _pendingBridgeFeeEpoch)) revert NoPendingBridgeFee();
        _checkActivationWindow(readyAt);
        // The treasury may have been removed since the proposal.
        if (_treasury == address(0)) revert TreasuryRequiredForNonZeroFees();

        uint16 newFeeBps = _pendingBridgeFeeBps;
        uint16 previousFeeBps = _bridgeFeeBps;
        _deletePendingBridgeFee();
        _bridgeFeeBps = newFeeBps;
        emit BridgeFeeUpdated(previousFeeBps, newFeeBps);
    }

    /// @notice The proposed fee raise and its activation window; all zero when none is pending.
    function getPendingBridgeFee() external view returns (uint256 newFeeBps, uint48 readyAt, uint48 expiresAt) {
        readyAt = _pendingBridgeFeeReadyAt;
        if (!_isLive(readyAt, _pendingBridgeFeeEpoch)) return (0, 0, 0);
        return (_pendingBridgeFeeBps, readyAt, readyAt + PROPOSAL_WINDOW);
    }

    function _deletePendingBridgeFee() private {
        delete _pendingBridgeFeeBps;
        delete _pendingBridgeFeeReadyAt;
        delete _pendingBridgeFeeEpoch;
    }

    // ------------------------------------------------------------------------
    // HEDERA TOKEN SERVICE
    // ------------------------------------------------------------------------
    // Every amount below is at most MAX_SUPPLY (2e15), so the int64 casts are exact.

    function _mintToSelf(uint256 amount) private {
        _callHts(0, abi.encodeCall(IHederaTokenService.mintToken, (token, int64(uint64(amount)), new bytes[](0))));
    }

    function _sendToken(address to, uint256 amount) private {
        _callHts(
            0, abi.encodeCall(IHederaTokenService.transferToken, (token, address(this), to, int64(uint64(amount))))
        );
    }

    /// @dev Moves tokens here with the allowance `account` gave this contract. Always from `msg.sender`.
    function _pull(address account, uint256 amount) private {
        _callHts(0, abi.encodeCall(IHederaTokenService.transferFrom, (token, account, address(this), amount)));
    }

    /// @dev HTS burns only from the treasury account, so the tokens are moved here first.
    function _burnFrom(address account, uint256 amount) private {
        _pull(account, amount);
        _callHts(0, abi.encodeCall(IHederaTokenService.burnToken, (token, int64(uint64(amount)), new int64[](0))));
    }

    /// @dev HTS reports failure either as a response code in a successful call or by reverting with the
    ///      code as its data. Both must become a revert, or a failed mint or burn would pass unnoticed.
    function _callHts(uint256 value, bytes memory data) private returns (bytes memory result) {
        bool success;
        (success, result) = HTS.call{value: value}(data);
        int64 responseCode = HederaResponseCodes.UNKNOWN;
        if (result.length >= 32) {
            uint256 word = abi.decode(result, (uint256));
            if (word <= uint256(uint64(type(int64).max))) responseCode = int64(uint64(word));
        }
        if (!success || responseCode != HederaResponseCodes.SUCCESS) {
            revert HtsCallFailed(bytes4(data), responseCode);
        }
    }
}
