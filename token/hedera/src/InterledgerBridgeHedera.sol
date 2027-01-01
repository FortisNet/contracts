// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {AccessControlDefaultAdminRules} from
    "@openzeppelin/contracts/access/extensions/AccessControlDefaultAdminRules.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {Address} from "@openzeppelin/contracts/utils/Address.sol";
import {HederaResponseCodes} from "hiero-contracts/common/HederaResponseCodes.sol";
import {ChainTypes} from "xfn-evm/ChainTypes.sol";

/// @dev What the bridge uses of `FortisNetTokenController`.
interface IBridgeController {
    function token() external view returns (address);
    function mintForBridge(
        bytes32 transferId,
        uint64 sourceChainId,
        bytes32 sourceBurnReference,
        uint32 sourceBurnIndex,
        address recipient,
        uint128 grossAmount,
        uint128 minimumRecipientAmount
    ) external returns (uint128 recipientAmount, uint128 feeAmount);
    function burnForBridge(bytes32 transferId, uint64 destinationChainId, uint128 amount) external;
    function getChainType(uint64 chainId) external view returns (uint8);
    function checkDelivery(address recipient, uint256 amount) external returns (int64 responseCode);
    /// @dev The most `bridge` could mint in one call now; zero while it could mint nothing.
    function mintableBy(address bridge) external view returns (uint256);
}

/// @dev HIP-719: an HTS token's address lets the caller associate itself with the token.
interface IAssociable {
    function associate() external returns (int64 responseCode);
}

/// @title FortisNet Interledger Bridge for Hedera
/// @notice Moves XFN between this chain and one paired chain. You lock tokens here; once validators
///         confirm the destination is ready, the locked tokens are burned here and the same amount
///         is minted to your recipient there. Until the burn, a lock can always be refunded to you
///         after its deadline.
/// @dev Remote finality is attested by two disjoint validator groups (no light client). Minting
///      requires both groups to sign the finalized burn, so one honest group prevents an unbacked mint.
///
///      Parties on either chain are `bytes32` values encoded per that chain's `ChainTypes` layout, so
///      one transfer format works for EVM and non-EVM counterparts. Transfer IDs, receipts and EIP-712
///      attestations are version 1 of the protocol, identical to `InterledgerBridge` on EVM chains, so
///      the two pair with each other. Counterparts register Hedera with chain type EVM.
///
///      What differs from the EVM bridge, because XFN on Hedera is a native HTS token:
///      - The token and the contract that mints and burns it are two addresses: `token` for balances and
///        transfers, `controller` for supply. The token's address is the one in transfers and pairings.
///      - The bridge associates itself with the token when deployed, as every Hedera account must before
///        it can hold one.
///      - `registerTransfer` refuses what could not be minted now: a recipient that could not be paid, an
///        amount above the controller's limit for one mint, and any transfer while bridge mints are paused
///        or this bridge is not the controller's bridge minter. That is the last step before the source
///        burn, so such a transfer is refunded on the source chain instead of being stranded.
///
///      `Receipt.transactionReference` of an event on Hedera is the 32-byte `transactionHash` that
///      JSON-RPC reports for it, never the 48-byte native hash or a digest of that, and `index` is the
///      `logIndex` from the same JSON-RPC log.
/// @custom:website https://fortisnet.io
/// @custom:contact support@fortisnet.io
/// @custom:security-contact security@fortisnet.io
/// @custom:version 1.0.0
contract InterledgerBridgeHedera is AccessControlDefaultAdminRules, EIP712, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;

    bytes32 public constant BRIDGE_TRANSFER_V1 = keccak256("FNX_BRIDGE_TRANSFER_V1");
    bytes32 public constant LOCK_FINALIZED = keccak256("LOCK_FINALIZED");
    bytes32 public constant REGISTRY_FINALIZED = keccak256("REGISTRY_FINALIZED");
    bytes32 public constant AUTHORIZE_BURN = keccak256("AUTHORIZE_BURN");
    bytes32 public constant BURN_FINALIZED = keccak256("BURN_FINALIZED");
    bytes32 public constant REFUND_FINALIZED = keccak256("REFUND_FINALIZED");
    bytes32 public constant SUPPLY_FINALIZED = keccak256("SUPPLY_FINALIZED");
    bytes32 public constant ATTESTATION_TYPEHASH = keccak256(
        "Attestation(bytes32 stage,bytes32 transferId,bytes32 evidenceHash,uint256 validatorEpoch,uint64 validUntil)"
    );
    uint256 public constant MAX_VALIDATORS_PER_GROUP = 32;
    /// @dev Fixed wait before a validator rotation can be activated; not adjustable. Rotating to keys
    ///      the administrator controls is the shortest path to an unbacked mint, so it must be visible
    ///      (`ValidatorsProposed`) for two days first.
    uint48 public constant CONFIG_DELAY = 2 days;
    /// @dev How long a rotation stays activatable once ready; after that it must be proposed again.
    uint48 public constant PROPOSAL_WINDOW = 7 days;
    /// @dev Can only cancel a pending rotation. Starts on the administrator; move it to an emergency
    ///      Safe, which can cancel in one transaction instead of waiting out a Timelock.
    bytes32 public constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");

    enum DepositStatus {
        None,
        Locked,
        Processing,
        Burned,
        Refunded,
        Cancelled
    }
    enum RegistryStatus {
        None,
        AwaitingBurn,
        Minted,
        Cancelled
    }

    // The fixed ABI encoding of this struct is part of the version-1 transfer ID protocol. Every
    // party is a `bytes32` encoded per the chain type of the chain it lives on; see `ChainTypes`.
    struct Transfer {
        uint256 sourceChainId;
        bytes32 sourceBridge;
        bytes32 sourceToken;
        uint256 destinationChainId;
        bytes32 destinationBridge;
        bytes32 destinationToken;
        uint256 nonce;
        bytes32 depositor;
        bytes32 recipient;
        uint256 amount;
        uint256 minimumRecipientAmount;
        bytes32 hashlock;
        uint64 refundAfter;
        uint64 burnBefore;
    }

    struct Receipt {
        // The transaction's 32-byte identifier (its hash on an EVM chain), or the SHA-256 digest of
        // a longer identifier; see `ChainTypes`.
        bytes32 transactionReference;
        // The position of the event inside the transaction under that chain's own ordering: the
        // block-relative `logIndex` on an EVM chain, zero where a transaction carries one event.
        uint256 index;
        uint256 blockNumber;
        bytes32 blockHash;
    }

    struct BurnEvidence {
        Receipt receipt;
        // Informational snapshot immediately after this burn, not a global supply oracle.
        uint256 supplyAfterBurn;
    }

    struct Certificate {
        uint256 epoch;
        uint64 validUntil;
        bytes[] signaturesA;
        bytes[] signaturesB;
    }

    struct ValidatorConfig {
        address[] groupA;
        address[] groupB;
        uint256 quorumA;
        uint256 quorumB;
    }

    struct Deposit {
        DepositStatus status;
        bytes32 registryReceiptHash;
    }

    struct Registry {
        RegistryStatus status;
        address registeredBy;
        Receipt lockReceipt;
        BurnEvidence burnEvidence;
        Receipt refundReceipt;
    }

    struct SupplyCheckpoint {
        uint256 blockNumber;
        bytes32 blockHash;
        uint256 totalSupply;
    }

    /// @notice The contract that creates and burns XFN on Hedera.
    IBridgeController public immutable controller;
    /// @notice The native XFN token.
    IERC20 public immutable token;
    /// @notice Hedera's chain ID at deployment: 295 on mainnet. Every step of a transfer refuses any other.
    uint256 public immutable localChainId;
    /// @notice The one chain this bridge is paired with.
    uint256 public immutable counterpartChainId;
    /// @notice The bridge on this chain that this one replaces, as a party; zero when it replaces none.
    /// @dev A replaced bridge can no longer mint, so this one mints what was burned on the paired chain
    ///      for it; see `mintInherited`.
    bytes32 public immutable predecessor;
    /// @notice The bridge on the paired chain that `predecessor` was paired with.
    bytes32 public immutable predecessorCounterpart;
    /// @notice The bridge on the paired chain, as a party; zero until `setCounterpart`, then permanent.
    bytes32 public counterpartBridge;
    /// @notice The XFN token on the paired chain, as a party.
    bytes32 public counterpartToken;
    /// @dev `ChainTypes` constant of the counterpart chain, copied from the token's registry at pairing.
    uint8 public counterpartChainType;
    /// @notice Number of transfers locked here so far; the next one takes it as its nonce.
    uint256 public nonce;
    /// @notice Counts the validator sets. A certificate is valid only for the epoch it names.
    uint256 public validatorEpoch;
    /// @notice Signatures needed from group A, and below from group B.
    uint256 public quorumA;
    uint256 public quorumB;
    /// @notice XFN held for transfers that are locked or processing. The bridge's balance above it is not escrow.
    uint256 public totalLocked;
    /// @notice XFN burned here for transfers that left, in total.
    uint256 public totalBurned;
    /// @notice XFN minted here for transfers that arrived for this bridge, before the bridge fee, in total.
    uint256 public totalMinted;
    /// @notice Minted for transfers that were addressed to `predecessor`; not part of `totalMinted`.
    uint256 public totalInherited;
    /// @notice XFN returned to depositors, in total.
    uint256 public totalRefunded;
    address[] private _groupA;
    address[] private _groupB;
    /// @notice A validator's group in the current set: 1 for A, 2 for B, zero for none.
    mapping(address => uint8) public validatorGroup;
    /// @dev Transfers locked here, by ID.
    mapping(bytes32 => Transfer) private _transfers;
    /// @notice State of a transfer locked here, by ID, and the registry receipt group B has to sign for its burn.
    mapping(bytes32 => Deposit) public deposits;
    /// @dev Transfers arriving here, by ID.
    mapping(bytes32 => Registry) private _registries;
    /// @notice The paired chain's total supply as last reported by `reportRemoteSupply`. Informational.
    SupplyCheckpoint public remoteSupply;
    /// @dev Validator rotation proposed by the administrator, waiting out `CONFIG_DELAY`.
    ValidatorConfig private _pendingValidators;
    uint48 private _pendingValidatorsReadyAt;
    uint64 private _pendingValidatorsEpoch;
    /// @dev Incremented whenever `DEFAULT_ADMIN_ROLE` changes hands or is renounced; a pending
    ///      rotation from an earlier epoch is void, so it never outlives the administrator that made it.
    uint64 private _proposalEpoch;

    /// @dev A constructor argument, a pairing or a validator set that is not allowed, or no pairing yet.
    error InvalidConfiguration();
    /// @dev An arriving transfer that is not for this bridge, this token or a recipient that can be minted to.
    error InvalidTransfer();
    /// @dev Zero, less than asked for, nothing to recover, or above the controller's limit for one mint.
    error InvalidAmount();
    /// @dev A recipient that is not an account of the paired chain's type, or is its bridge or token.
    error InvalidParty();
    /// @dev `responseCode` is a `HederaResponseCodes` value, e.g. 184 for an account that is not
    ///      associated with the token.
    error RecipientCannotReceive(address recipient, int64 responseCode);
    /// @dev Bridge mints are paused, or this bridge is not the controller's bridge minter.
    error MintingClosed();
    /// @dev The bridge could not associate itself with the token when deployed.
    error AssociationFailed();
    /// @dev Too early or too late for this step, or deadlines that are not in order.
    error InvalidDeadline();
    /// @dev The transfer is not at the step this call needs.
    error InvalidState();
    /// @dev A receipt or checkpoint with an empty field, or a checkpoint that is not newer.
    error InvalidReceipt();
    /// @dev A certificate of another validator epoch, expired, or without exactly the quorum of signatures.
    error InvalidCertificate();
    /// @dev A signer outside the group, or signatures not in ascending order of address.
    error InvalidSignature();
    /// @dev No hashlock, or a secret that does not match it.
    error InvalidPreimage();
    /// @dev The chain's ID is not the one the bridge was deployed on.
    error WrongChain();
    error NoPendingValidators();
    error ProposalNotReady(uint48 readyAt);
    error ProposalExpired(uint48 expiredAt);

    event CounterpartConfigured(bytes32 indexed bridge, bytes32 indexed token, uint8 chainType);
    event ValidatorsConfigured(
        uint256 indexed epoch, address[] groupA, address[] groupB, uint256 quorumA, uint256 quorumB
    );
    event TransferLocked(bytes32 indexed transferId, Transfer transfer);
    event TransferRegistered(bytes32 indexed transferId, address indexed relayer, Receipt lockReceipt);
    event TransferProcessing(bytes32 indexed transferId, Receipt registryReceipt);
    event TransferBurned(
        bytes32 indexed transferId, uint256 amount, uint256 supplyAfterBurn, bytes32 registryReceiptHash
    );
    event TransferMinted(
        bytes32 indexed transferId,
        address indexed recipient,
        uint256 grossAmount,
        uint256 recipientAmount,
        uint256 feeAmount,
        BurnEvidence evidence
    );
    event TransferInherited(
        bytes32 indexed transferId,
        address indexed recipient,
        uint256 grossAmount,
        uint256 recipientAmount,
        uint256 feeAmount,
        BurnEvidence evidence
    );
    event TransferRefunded(bytes32 indexed transferId, address indexed depositor, uint256 amount, bool wasProcessing);
    event RegistryCancelled(bytes32 indexed transferId, Receipt refundReceipt);
    event RemoteSupplyUpdated(uint256 indexed blockNumber, bytes32 blockHash, uint256 totalSupply);
    event ExcessRecovered(address indexed recipient, uint256 amount);
    event RecoveredHbar(address indexed recipient, uint256 tinybars);
    event ValidatorsProposed(address[] groupA, address[] groupB, uint256 quorumA, uint256 quorumB, uint48 readyAt);
    event ValidatorProposalCancelled();
    event ProposalsInvalidated(uint64 newEpoch);

    modifier onLocalChain() {
        _checkLocalChain();
        _;
    }

    /// @dev A function, not code repeated in every use of the modifier: the contract is near the size limit.
    function _checkLocalChain() private view {
        if (block.chainid != localChainId) revert WrongChain();
    }

    /// @param admin Governance account; also receives `GUARDIAN_ROLE` until it is handed on.
    /// @param localController The `FortisNetTokenController` on Hedera, not the token.
    /// @param remoteChainId The paired chain.
    /// @param config Initial validator groups and quorums.
    /// @param replacedBridge The bridge on this chain that this one replaces, as a party; zero for none.
    ///        It must lead to the same paired chain.
    /// @param replacedCounterpart The bridge on the paired chain that `replacedBridge` was paired with;
    ///        zero exactly when `replacedBridge` is.
    constructor(
        address admin,
        address localController,
        uint256 remoteChainId,
        ValidatorConfig memory config,
        bytes32 replacedBridge,
        bytes32 replacedCounterpart
    ) AccessControlDefaultAdminRules(2 days, admin) EIP712("FortisNet Interledger Bridge", "1") {
        // The token takes chain IDs as uint64; a larger ID could lock and burn but never mint.
        if (
            localController.code.length == 0 || remoteChainId == 0 || remoteChainId == block.chainid
                || remoteChainId > type(uint64).max || block.chainid > type(uint64).max
        ) {
            revert InvalidConfiguration();
        }
        controller = IBridgeController(localController);
        token = IERC20(controller.token());
        // Both or neither. A bridge cannot replace itself, the token, the controller, or something that
        // is no EVM account.
        if (
            (replacedBridge == bytes32(0)) != (replacedCounterpart == bytes32(0))
                || (
                    replacedBridge != bytes32(0)
                        && (
                            !ChainTypes.isEvmParty(replacedBridge) || replacedBridge == ChainTypes.evmParty(address(this))
                                || replacedBridge == ChainTypes.evmParty(address(token))
                                || replacedBridge == ChainTypes.evmParty(localController)
                        )
                )
        ) {
            revert InvalidConfiguration();
        }
        predecessor = replacedBridge;
        predecessorCounterpart = replacedCounterpart;
        if (IAssociable(address(token)).associate() != HederaResponseCodes.SUCCESS) revert AssociationFailed();
        localChainId = block.chainid;
        counterpartChainId = remoteChainId;
        // The initial set is public in the creation code; every later rotation waits `CONFIG_DELAY`.
        _configureValidators(config);
        _grantRole(GUARDIAN_ROLE, admin);
    }

    /// @notice Pair this bridge with its counterpart bridge and token. One-time and permanent.
    /// @dev The counterpart chain must already be registered on the local token; both parties must be
    ///      well formed for its chain type. Remote addresses cannot be checked from here, so verify
    ///      them before calling.
    function setCounterpart(bytes32 remoteBridge, bytes32 remoteToken)
        external
        onlyRole(DEFAULT_ADMIN_ROLE)
        onLocalChain
    {
        if (counterpartBridge != bytes32(0)) revert InvalidConfiguration();
        uint8 chainType = controller.getChainType(uint64(counterpartChainId));
        if (!ChainTypes.isValidParty(remoteBridge, chainType) || !ChainTypes.isValidParty(remoteToken, chainType)) {
            revert InvalidConfiguration();
        }
        counterpartBridge = remoteBridge;
        counterpartToken = remoteToken;
        counterpartChainType = chainType;
        emit CounterpartConfigured(remoteBridge, remoteToken, chainType);
    }

    /// @notice Propose new validator groups, activatable after `CONFIG_DELAY`. Replaces any pending
    ///         proposal and restarts the clock.
    /// @dev Validated now and again at activation. Activation voids unused certificates but never
    ///      affects transfers or burns already made.
    function proposeValidators(ValidatorConfig calldata config) external onlyRole(DEFAULT_ADMIN_ROLE) onLocalChain {
        _validateValidatorConfig(config);
        if (_isLive(_pendingValidatorsReadyAt, _pendingValidatorsEpoch)) emit ValidatorProposalCancelled();

        uint48 readyAt = uint48(block.timestamp) + CONFIG_DELAY;
        _pendingValidators.groupA = config.groupA;
        _pendingValidators.groupB = config.groupB;
        _pendingValidators.quorumA = config.quorumA;
        _pendingValidators.quorumB = config.quorumB;
        _pendingValidatorsReadyAt = readyAt;
        _pendingValidatorsEpoch = _proposalEpoch;
        emit ValidatorsProposed(config.groupA, config.groupB, config.quorumA, config.quorumB, readyAt);
    }

    /// @notice Cancel the pending rotation. Administrator or guardian.
    function cancelValidatorProposal() external {
        if (!hasRole(DEFAULT_ADMIN_ROLE, _msgSender()) && !hasRole(GUARDIAN_ROLE, _msgSender())) {
            revert AccessControlUnauthorizedAccount(_msgSender(), GUARDIAN_ROLE);
        }
        if (!_isLive(_pendingValidatorsReadyAt, _pendingValidatorsEpoch)) revert NoPendingValidators();
        _deletePendingValidators();
        emit ValidatorProposalCancelled();
    }

    /// @notice Install the proposed validators. Anyone may call this once the proposal is ready and
    ///         within `PROPOSAL_WINDOW`; a change of administrator voids it.
    function activateValidators() external onLocalChain {
        uint48 readyAt = _pendingValidatorsReadyAt;
        if (readyAt == 0 || _pendingValidatorsEpoch != _proposalEpoch) revert NoPendingValidators();
        if (block.timestamp < readyAt) revert ProposalNotReady(readyAt);
        uint48 expiresAt = readyAt + PROPOSAL_WINDOW;
        if (block.timestamp > expiresAt) revert ProposalExpired(expiresAt);

        ValidatorConfig memory config = _pendingValidators;
        _deletePendingValidators();
        _configureValidators(config);
    }

    /// @notice The pending rotation and its activation window; empty when none is pending.
    function getPendingValidators()
        external
        view
        returns (ValidatorConfig memory config, uint48 readyAt, uint48 expiresAt)
    {
        readyAt = _pendingValidatorsReadyAt;
        if (!_isLive(readyAt, _pendingValidatorsEpoch)) return (config, 0, 0);
        return (_pendingValidators, readyAt, readyAt + PROPOSAL_WINDOW);
    }

    /// @notice Renounce one of your roles. When the administrator renounces, a pending rotation is voided.
    function renounceRole(bytes32 role, address account) public override {
        // Checked before the call: anyone may "renounce" a role they lack, which must void nothing.
        bool adminRenounces = role == DEFAULT_ADMIN_ROLE && account == defaultAdmin();
        super.renounceRole(role, account);
        if (adminRenounces) _invalidateProposals();
    }

    /// @dev On handover, removes `GUARDIAN_ROLE` from the outgoing administrator (so it cannot keep
    ///      cancelling its successor's rotations) and voids its pending rotation.
    function _acceptDefaultAdminTransfer() internal override {
        address outgoing = defaultAdmin();
        (address incoming,) = pendingDefaultAdmin();
        super._acceptDefaultAdminTransfer();
        if (outgoing == incoming) return;
        _revokeRole(GUARDIAN_ROLE, outgoing);
        _invalidateProposals();
    }

    function _isLive(uint48 readyAt, uint64 epoch) private view returns (bool) {
        return readyAt != 0 && epoch == _proposalEpoch && block.timestamp <= uint256(readyAt) + PROPOSAL_WINDOW;
    }

    function _deletePendingValidators() private {
        delete _pendingValidators;
        delete _pendingValidatorsReadyAt;
        delete _pendingValidatorsEpoch;
    }

    function _invalidateProposals() private {
        uint64 epoch = ++_proposalEpoch;
        emit ProposalsInvalidated(epoch);
    }

    /// @notice The current validators of both groups.
    function validators() external view returns (address[] memory groupA, address[] memory groupB) {
        return (_groupA, _groupB);
    }

    /// @notice Step 1 (source chain, by the sender): lock tokens to send to `recipient` on the paired
    ///         chain. The recipient, amount and deadlines cannot be changed afterwards. If the transfer
    ///         is not processed by `refundAfter`, anyone can refund it to you.
    /// @dev `recipient` is encoded per the paired chain's `ChainTypes` layout; for an EVM chain it is
    ///      the address left-padded to 32 bytes. Smart wallets may need a different recipient there.
    function lockForBridge(
        bytes32 recipient,
        uint256 amount,
        uint256 minimumReceived,
        uint256 minimumRecipientAmount,
        bytes32 hashlock,
        uint64 refundAfter,
        uint64 burnBefore
    ) external nonReentrant onLocalChain returns (bytes32 id) {
        if (counterpartBridge == bytes32(0)) revert InvalidConfiguration();
        if (amount == 0) revert InvalidAmount();
        // The remote bridge or token as recipient could never be minted to, so refuse it up front.
        if (
            !ChainTypes.isValidParty(recipient, counterpartChainType) || recipient == counterpartBridge
                || recipient == counterpartToken
        ) {
            revert InvalidParty();
        }
        if (hashlock == bytes32(0)) revert InvalidPreimage();
        if (refundAfter <= block.timestamp || burnBefore <= refundAfter) revert InvalidDeadline();
        uint256 beforeBalance = token.balanceOf(address(this));
        _pullEscrow(msg.sender, amount);
        uint256 received = token.balanceOf(address(this)) - beforeBalance;
        if (received == 0 || received < minimumReceived || minimumRecipientAmount > received) {
            revert InvalidAmount();
        }
        Transfer memory transfer = Transfer(
            localChainId,
            ChainTypes.evmParty(address(this)),
            ChainTypes.evmParty(address(token)),
            counterpartChainId,
            counterpartBridge,
            counterpartToken,
            nonce++,
            ChainTypes.evmParty(msg.sender),
            recipient,
            received,
            minimumRecipientAmount,
            hashlock,
            refundAfter,
            burnBefore
        );
        id = computeTransferId(transfer);
        _transfers[id] = transfer;
        deposits[id].status = DepositStatus.Locked;
        totalLocked += received;
        emit TransferLocked(id, transfer);
    }

    /// @notice Step 2 (destination chain, anyone relaying): open the transfer's registry once validator
    ///         group A attests the source lock is final. This never authorizes a mint.
    /// @dev Reverts if the transfer could not be minted now: `MintingClosed` while bridge mints are paused
    ///      or this bridge is not the bridge minter, `InvalidAmount` above the limit for one mint, and
    ///      `RecipientCannotReceive` if the recipient could not be paid. Once the cause is gone, the same
    ///      registration may be sent again until `refundAfter`; after that the source refunds.
    function registerTransfer(Transfer calldata transfer, Receipt calldata receipt, Certificate calldata certificate)
        external
        nonReentrant
        onLocalChain
    {
        _validateIncoming(transfer);
        if (block.timestamp >= transfer.refundAfter) revert InvalidDeadline();
        _validateReceipt(receipt);
        bytes32 id = computeTransferId(transfer);
        if (_registries[id].status != RegistryStatus.None) revert InvalidState();
        _authorize(LOCK_FINALIZED, id, keccak256(abi.encode(receipt)), certificate, true, false);
        _checkRecipient(address(uint160(uint256(transfer.recipient))), transfer.amount);
        Registry storage registry = _registries[id];
        registry.status = RegistryStatus.AwaitingBurn;
        registry.registeredBy = msg.sender;
        registry.lockReceipt = receipt;
        emit TransferRegistered(id, msg.sender, receipt);
    }

    /// @notice Step 3 (source chain): mark the deposit as processing once group A attests the
    ///         destination registry is final. From here it is refundable only after `burnBefore`, and
    ///         only if it was never burned.
    function markProcessing(bytes32 id, Receipt calldata registryReceipt, Certificate calldata certificate)
        external
        onLocalChain
    {
        Deposit storage deposit = deposits[id];
        if (deposit.status != DepositStatus.Locked) revert InvalidState();
        if (block.timestamp >= _transfers[id].refundAfter) revert InvalidDeadline();
        _validateReceipt(registryReceipt);
        bytes32 evidenceHash = keccak256(abi.encode(registryReceipt));
        _authorize(REGISTRY_FINALIZED, id, evidenceHash, certificate, true, false);
        deposit.status = DepositStatus.Processing;
        deposit.registryReceiptHash = evidenceHash;
        emit TransferProcessing(id, registryReceipt);
    }

    /// @notice Step 4 (source chain): burn the locked tokens, given the depositor's secret and group
    ///         B's authorization. The secret alone is not enough.
    function burnTransfer(bytes32 id, bytes32 preimage, Certificate calldata certificate)
        external
        nonReentrant
        onLocalChain
    {
        Deposit storage deposit = deposits[id];
        Transfer storage transfer = _transfers[id];
        if (deposit.status != DepositStatus.Processing) revert InvalidState();
        if (block.timestamp >= transfer.burnBefore) revert InvalidDeadline();
        if (sha256(abi.encodePacked(preimage)) != transfer.hashlock) revert InvalidPreimage();
        _authorize(AUTHORIZE_BURN, id, deposit.registryReceiptHash, certificate, false, true);
        deposit.status = DepositStatus.Burned;
        totalLocked -= transfer.amount;
        totalBurned += transfer.amount;
        // The controller burns only from its own balance, so it needs an allowance to collect the escrow;
        // it is for the exact amount and used up in this call. `burnForBridge` requires this bridge to be
        // the appointed minter and emits `BridgeBurn`. The counterpart ID was bounded to 64 bits by the
        // constructor and registered on the controller before pairing.
        token.forceApprove(address(controller), transfer.amount);
        controller.burnForBridge(id, uint64(counterpartChainId), transfer.amount.toUint128());
        emit TransferBurned(id, transfer.amount, token.totalSupply(), deposit.registryReceiptHash);
    }

    /// @notice Step 5 (destination chain, anyone relaying): mint to the recipient once both validator
    ///         groups attest the burn is final.
    /// @dev There is no deadline after the burn; an expired certificate is simply reissued. If the
    ///      recipient dissociated from the token after registration, this reverts until they associate again.
    function mintFromBurn(Transfer calldata transfer, BurnEvidence calldata evidence, Certificate calldata certificate)
        external
        nonReentrant
        onLocalChain
    {
        _validateIncoming(transfer);
        _validateReceipt(evidence.receipt);
        bytes32 id = computeTransferId(transfer);
        Registry storage registry = _registries[id];
        if (registry.status != RegistryStatus.AwaitingBurn) revert InvalidState();
        _authorize(BURN_FINALIZED, id, keccak256(abi.encode(evidence)), certificate, true, true);
        registry.status = RegistryStatus.Minted;
        registry.burnEvidence = evidence;
        totalMinted += transfer.amount;
        (uint128 recipientAmount, uint128 feeAmount) = _mint(id, transfer, evidence);
        emit TransferMinted(
            id, address(uint160(uint256(transfer.recipient))), transfer.amount, recipientAmount, feeAmount, evidence
        );
    }

    /// @notice Mint a transfer that was burned on the paired chain for the bridge this one replaced,
    ///         once both validator groups of this bridge attest that burn. Anyone relaying may call.
    /// @dev The replaced bridge lost the minter role when this one was appointed, so nothing burned
    ///      for it could arrive otherwise. The transfer keeps its ID, which names the replaced bridge,
    ///      and the controller mints an ID once, whichever bridge asks: neither bridge can mint it
    ///      twice. It was never registered here, so there is no registry to check or to close. If the
    ///      recipient cannot receive the token, this reverts until they can.
    function mintInherited(Transfer calldata transfer, BurnEvidence calldata evidence, Certificate calldata certificate)
        external
        nonReentrant
        onLocalChain
    {
        if (predecessor == bytes32(0)) revert InvalidTransfer();
        _validateArriving(transfer, predecessorCounterpart, predecessor);
        _validateReceipt(evidence.receipt);
        bytes32 id = computeTransferId(transfer);
        _authorize(BURN_FINALIZED, id, keccak256(abi.encode(evidence)), certificate, true, true);
        totalInherited += transfer.amount;
        (uint128 recipientAmount, uint128 feeAmount) = _mint(id, transfer, evidence);
        emit TransferInherited(
            id, address(uint160(uint256(transfer.recipient))), transfer.amount, recipientAmount, feeAmount, evidence
        );
    }

    /// @dev `_validateArriving` has already required a well-formed EVM party, so the plain cast is exact.
    function _mint(bytes32 id, Transfer calldata transfer, BurnEvidence calldata evidence)
        private
        returns (uint128 recipientAmount, uint128 feeAmount)
    {
        return controller.mintForBridge(
            id,
            transfer.sourceChainId.toUint64(),
            evidence.receipt.transactionReference,
            evidence.receipt.index.toUint32(),
            address(uint160(uint256(transfer.recipient))),
            transfer.amount.toUint128(),
            transfer.minimumRecipientAmount.toUint128()
        );
    }

    /// @notice Refund an unprocessed deposit to its depositor after `refundAfter`. Anyone may call.
    function refundDeposit(bytes32 id) external nonReentrant onLocalChain {
        if (deposits[id].status != DepositStatus.Locked) revert InvalidState();
        if (block.timestamp < _transfers[id].refundAfter) revert InvalidDeadline();
        _refund(id, false);
    }

    /// @notice Refund a processing deposit to its depositor once `burnBefore` has passed without a burn.
    ///         Anyone may call.
    function cancelProcessing(bytes32 id) external nonReentrant onLocalChain {
        if (deposits[id].status != DepositStatus.Processing) revert InvalidState();
        if (block.timestamp < _transfers[id].burnBefore) revert InvalidDeadline();
        _refund(id, true);
    }

    /// @notice Close the destination registry of a transfer that was refunded on the source chain, once
    ///         both groups attest it. Bookkeeping only; it never refunds or mints anything.
    function cancelRegistration(Transfer calldata transfer, Receipt calldata receipt, Certificate calldata certificate)
        external
        onLocalChain
    {
        _validateIncoming(transfer);
        _validateReceipt(receipt);
        bytes32 id = computeTransferId(transfer);
        if (_registries[id].status != RegistryStatus.AwaitingBurn) revert InvalidState();
        // The source may burn only before this deadline. Waiting until then makes
        // source cancellation and destination registry cancellation mutually exclusive.
        if (block.timestamp < transfer.burnBefore) revert InvalidDeadline();
        _authorize(REFUND_FINALIZED, id, keccak256(abi.encode(receipt)), certificate, true, true);
        _registries[id].status = RegistryStatus.Cancelled;
        _registries[id].refundReceipt = receipt;
        emit RegistryCancelled(id, receipt);
    }

    /// @notice Record the paired chain's total supply at a finalized block, as attested by both groups.
    ///         Informational only; it never authorizes a mint.
    function reportRemoteSupply(SupplyCheckpoint calldata checkpoint, Certificate calldata certificate)
        external
        onLocalChain
    {
        if (counterpartBridge == bytes32(0)) revert InvalidConfiguration();
        if (checkpoint.blockNumber <= remoteSupply.blockNumber || checkpoint.blockHash == bytes32(0)) {
            revert InvalidReceipt();
        }
        _authorize(SUPPLY_FINALIZED, bytes32(0), keccak256(abi.encode(checkpoint)), certificate, true, true);
        remoteSupply = checkpoint;
        emit RemoteSupplyUpdated(checkpoint.blockNumber, checkpoint.blockHash, checkpoint.totalSupply);
    }

    /// @notice Return tokens sent to the bridge directly (not through `lockForBridge`). Administrator only.
    /// @dev Only the balance above `totalLocked` can leave; escrowed deposits are never reachable here.
    function recoverExcess(address recipient) external onlyRole(DEFAULT_ADMIN_ROLE) onLocalChain nonReentrant {
        if (recipient == address(0) || recipient == address(this)) revert InvalidAmount();
        uint256 excess = token.balanceOf(address(this)) - totalLocked;
        if (excess == 0) revert InvalidAmount();
        _sendEscrow(recipient, excess);
        emit ExcessRecovered(recipient, excess);
    }

    /// @notice Return all HBAR held by the bridge. Administrator only; the bridge never needs any.
    /// @dev A native Hedera transfer can credit a contract without running its code.
    function recoverHbar(address payable recipient) external onlyRole(DEFAULT_ADMIN_ROLE) nonReentrant {
        if (recipient == address(0) || recipient == address(this)) revert InvalidParty();
        uint256 amount = address(this).balance;
        if (amount == 0) revert InvalidAmount();
        Address.sendValue(recipient, amount);
        emit RecoveredHbar(recipient, amount);
    }

    /// @notice A transfer locked on this chain, by ID.
    function getTransfer(bytes32 id) external view returns (Transfer memory) {
        return _transfers[id];
    }

    /// @notice The registry of a transfer arriving on this chain, by ID.
    function getRegistry(bytes32 id) external view returns (Registry memory) {
        return _registries[id];
    }

    /// @notice The ID of a transfer; identical on both chains.
    function computeTransferId(Transfer memory transfer) public pure returns (bytes32) {
        return keccak256(abi.encode(BRIDGE_TRANSFER_V1, transfer));
    }

    /// @notice The EIP-712 digest validators sign for one step of a transfer.
    /// @dev Compute it on the chain and contract that will consume the certificate.
    function attestationDigest(bytes32 stage, bytes32 id, bytes32 evidenceHash, uint256 epoch, uint64 validUntil)
        public
        view
        returns (bytes32)
    {
        return _hashTypedDataV4(keccak256(abi.encode(ATTESTATION_TYPEHASH, stage, id, evidenceHash, epoch, validUntil)));
    }

    function _refund(bytes32 id, bool wasProcessing) private {
        Transfer storage transfer = _transfers[id];
        deposits[id].status = wasProcessing ? DepositStatus.Cancelled : DepositStatus.Refunded;
        totalLocked -= transfer.amount;
        totalRefunded += transfer.amount;
        // The depositor was recorded from `msg.sender` by `lockForBridge`, so it is always an EVM party.
        address depositor = address(uint160(uint256(transfer.depositor)));
        _sendEscrow(depositor, transfer.amount);
        emit TransferRefunded(id, depositor, transfer.amount, wasProcessing);
    }

    /// @dev Takes `amount` from `from`, using the allowance `from` gave this bridge. XFN on Hedera has no
    ///      transfer fee and can never have one, so what is sent is what arrives.
    function _pullEscrow(address from, uint256 amount) private {
        token.safeTransferFrom(from, address(this), amount);
    }

    function _sendEscrow(address to, uint256 amount) private {
        token.safeTransfer(to, amount);
    }

    /// @dev What would stop the mint later is refused here, while the sender can still be refunded.
    function _checkRecipient(address recipient, uint256 amount) private {
        uint256 limit = controller.mintableBy(address(this));
        if (limit == 0) revert MintingClosed();
        if (amount > limit) revert InvalidAmount();
        int64 responseCode = controller.checkDelivery(recipient, amount);
        if (responseCode != HederaResponseCodes.SUCCESS) revert RecipientCannotReceive(recipient, responseCode);
    }

    function _validateIncoming(Transfer calldata transfer) private view {
        _validateArriving(transfer, counterpartBridge, ChainTypes.evmParty(address(this)));
    }

    /// @dev A transfer from `sourceBridge` on the paired chain to `destinationBridge` on this one.
    function _validateArriving(Transfer calldata transfer, bytes32 sourceBridge, bytes32 destinationBridge)
        private
        view
    {
        bytes32 self = ChainTypes.evmParty(address(this));
        bytes32 localToken = ChainTypes.evmParty(address(token));
        if (
            // This bridge, this token and the controller can never receive a mint; see `lockForBridge`.
            // The recipient must be a well-formed EVM party because it is minted to on this chain; the
            // depositor lives on the counterpart and is checked against that chain's type.
            counterpartBridge == bytes32(0) || transfer.sourceChainId != counterpartChainId
                || transfer.sourceBridge != sourceBridge || transfer.sourceToken != counterpartToken
                || transfer.destinationChainId != localChainId || transfer.destinationBridge != destinationBridge
                || transfer.destinationToken != localToken || !ChainTypes.isEvmParty(transfer.recipient)
                || transfer.recipient == self || transfer.recipient == localToken
                || transfer.recipient == ChainTypes.evmParty(address(controller))
                || !ChainTypes.isValidParty(transfer.depositor, counterpartChainType) || transfer.amount == 0
                || transfer.minimumRecipientAmount > transfer.amount || transfer.hashlock == bytes32(0)
                || transfer.refundAfter == 0 || transfer.burnBefore <= transfer.refundAfter
        ) {
            revert InvalidTransfer();
        }
    }

    function _validateReceipt(Receipt calldata receipt) private pure {
        if (receipt.transactionReference == bytes32(0) || receipt.blockHash == bytes32(0) || receipt.blockNumber == 0) {
            revert InvalidReceipt();
        }
    }

    function _authorize(
        bytes32 stage,
        bytes32 id,
        bytes32 evidenceHash,
        Certificate calldata certificate,
        bool requireA,
        bool requireB
    ) private view {
        if (certificate.epoch != validatorEpoch || block.timestamp > certificate.validUntil) {
            revert InvalidCertificate();
        }
        bytes32 digest = attestationDigest(stage, id, evidenceHash, certificate.epoch, certificate.validUntil);
        if (requireA) _verifyGroup(digest, certificate.signaturesA, 1, quorumA);
        if (requireB) _verifyGroup(digest, certificate.signaturesB, 2, quorumB);
    }

    function _verifyGroup(bytes32 digest, bytes[] calldata signatures, uint8 group, uint256 quorum) private view {
        // Exact quorum bounds gas and makes the wire format deterministic.
        if (signatures.length != quorum) revert InvalidCertificate();
        address previous;
        for (uint256 i; i < signatures.length; ++i) {
            address signer = ECDSA.recover(digest, signatures[i]);
            if (signer <= previous || validatorGroup[signer] != group) revert InvalidSignature();
            previous = signer;
        }
    }

    /// @dev Everything `_configureValidators` would refuse, checked without touching storage so a
    ///      proposal that could never activate is rejected when it is made.
    function _validateValidatorConfig(ValidatorConfig memory config) private pure {
        if (
            config.quorumA == 0 || config.quorumA > config.groupA.length || config.quorumB == 0
                || config.quorumB > config.groupB.length || config.groupA.length > MAX_VALIDATORS_PER_GROUP
                || config.groupB.length > MAX_VALIDATORS_PER_GROUP
        ) revert InvalidConfiguration();
        uint256 total = config.groupA.length + config.groupB.length;
        for (uint256 i; i < total; ++i) {
            address member = i < config.groupA.length ? config.groupA[i] : config.groupB[i - config.groupA.length];
            if (member == address(0)) revert InvalidConfiguration();
            for (uint256 j = i + 1; j < total; ++j) {
                address other = j < config.groupA.length ? config.groupA[j] : config.groupB[j - config.groupA.length];
                if (member == other) revert InvalidConfiguration();
            }
        }
    }

    function _configureValidators(ValidatorConfig memory config) private {
        _validateValidatorConfig(config);
        for (uint256 i; i < _groupA.length; ++i) {
            delete validatorGroup[_groupA[i]];
        }
        for (uint256 i; i < _groupB.length; ++i) {
            delete validatorGroup[_groupB[i]];
        }
        _installGroup(config.groupA, 1);
        _installGroup(config.groupB, 2);
        _groupA = config.groupA;
        _groupB = config.groupB;
        quorumA = config.quorumA;
        quorumB = config.quorumB;
        ++validatorEpoch;
        emit ValidatorsConfigured(validatorEpoch, config.groupA, config.groupB, quorumA, quorumB);
    }

    function _installGroup(address[] memory members, uint8 group) private {
        for (uint256 i; i < members.length; ++i) {
            if (members[i] == address(0) || validatorGroup[members[i]] != 0) revert InvalidConfiguration();
            validatorGroup[members[i]] = group;
        }
    }
}
