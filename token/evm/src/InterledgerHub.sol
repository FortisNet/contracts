// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {ChainTypes} from "./ChainTypes.sol";
/// @dev The parts of `FortisNetToken` the hub uses.

interface IHubToken is IERC20 {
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
    function getMaxBridgeMintAmount() external view returns (uint256);
}

/// @title FortisNet Interledger Hub
/// @notice Moves XFN between this chain and many others, one route for each. Every other chain keeps its own bridge,
///         paired with this contract, so XFN can go from any of them to any other by way of this chain.
/// @dev Speaks version 1 of the protocol of `InterledgerBridge` on every route: the same transfer IDs, attestations and
///      steps. A bridge on another chain cannot tell the hub from an `InterledgerBridge` and needs no change. What the
///      hub adds is what one contract needs to serve chains that do not trust each other:
///
///      - A route has its own two validator groups. One route's validators can attest nothing about another.
///      - A chain can never send back more XFN than it has. The hub counts what each chain can hold: what governance
///        declared when it opened the route, plus what the hub burned towards it, minus what came back. Whoever
///        controls a whole chain or all of its validators can therefore not mint more than that chain's own XFN.
///      - What arrives from one chain in a day, less what leaves for it, is limited, so that there is time to pause its
///        route.
///      - A chain's bridge can be replaced. Transfers under way on the old route still finish.
///
///      Design, operation and every failure: `docs/hub.md`.
/// @custom:website https://fortisnet.io
/// @custom:contact support@fortisnet.io
/// @custom:security-contact security@fortisnet.io
/// @custom:version 1.0.0
contract InterledgerHub is EIP712, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;

    bytes32 public constant BRIDGE_TRANSFER_V1 = keccak256("FNX_BRIDGE_TRANSFER_V1");
    bytes32 public constant LOCK_FINALIZED = keccak256("LOCK_FINALIZED");
    bytes32 public constant REGISTRY_FINALIZED = keccak256("REGISTRY_FINALIZED");
    bytes32 public constant AUTHORIZE_BURN = keccak256("AUTHORIZE_BURN");
    bytes32 public constant BURN_FINALIZED = keccak256("BURN_FINALIZED");
    bytes32 public constant REFUND_FINALIZED = keccak256("REFUND_FINALIZED");
    bytes32 public constant ATTESTATION_TYPEHASH = keccak256(
        "Attestation(bytes32 stage,bytes32 transferId,bytes32 evidenceHash,uint256 validatorEpoch,uint64 validUntil)"
    );
    uint256 public constant MAX_VALIDATORS_PER_GROUP = 32;
    /// @dev Fixed wait before a proposal can be activated; not adjustable.
    uint48 public constant CONFIG_DELAY = 2 days;
    /// @dev How long a proposal stays activatable once it is ready.
    uint48 public constant PROPOSAL_WINDOW = 7 days;
    /// @dev The whole protocol's supply target: 2 billion XFN, on all chains together.
    uint256 public constant MAX_SUPPLY = 2_000_000_000 * 1e6;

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

    // These four are the structs of `InterledgerBridge`, field for field. Their encoding is part of the protocol.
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
        bytes32 transactionReference;
        uint256 index;
        uint256 blockNumber;
        bytes32 blockHash;
    }

    struct BurnEvidence {
        Receipt receipt;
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

    /// @dev What governance decides about a chain, when it opens or replaces a route and later.
    struct ChainLimits {
        /// @dev XFN on that chain that did not come from the hub, such as its genesis supply. Added to what the chain
        ///      may send back, so it must be declared exactly once. Where chains are also connected directly, it is
        ///      a credit instead: how much more may arrive from the chain than was sent there.
        uint256 addedSupply;
        /// @dev Most XFN that may arrive from the chain within a day, beyond what leaves for it.
        uint256 dailyLimit;
    }

    struct RouteConfig {
        uint64 chainId;
        /// @dev The bridge and the token on that chain, encoded for its chain type.
        bytes32 bridge;
        bytes32 token;
        ChainLimits limits;
        ValidatorConfig validators;
    }

    /// @dev One bridge on another chain. Named by `routeIdOf(chainId, bridge)` and never deleted.
    struct Route {
        uint64 chainId;
        uint8 chainType;
        /// @dev Stops everything on the route except refunds.
        bool paused;
        uint16 quorumA;
        uint16 quorumB;
        /// @dev Counts the route's validator sets. Zero: the route does not exist.
        uint64 epoch;
        bytes32 bridge;
        bytes32 token;
        address[] groupA;
        address[] groupB;
    }

    /// @dev What the hub knows about one chain, whatever routes lead to it.
    struct ChainAccount {
        /// @dev The route that new transfers use. Older ones only finish what they started.
        bytes32 activeRoute;
        /// @dev Most XFN that can exist there, and so the most that can come back.
        uint128 supply;
        uint128 dailyLimit;
        /// @dev What was left of the daily limit at `usedAt`. It fills up again evenly over a day.
        uint128 allowance;
        uint48 usedAt;
    }

    /// @dev A transfer locked here. The rest of its fields follow from its route.
    struct Deposit {
        DepositStatus status;
        uint64 refundAfter;
        uint64 burnBefore;
        address depositor;
        uint128 amount;
        uint128 minimumRecipientAmount;
        bytes32 routeId;
        bytes32 recipient;
        bytes32 hashlock;
        uint256 nonce;
        bytes32 registryReceiptHash;
    }

    struct Proposal {
        /// @dev Hash of the arguments; whoever activates it supplies the same ones again.
        bytes32 content;
        uint48 readyAt;
        /// @dev Administrator epoch it was proposed in; void in any other.
        uint64 epoch;
    }

    /// @dev Slot of the proposal to replace the administrator.
    bytes32 public constant ADMIN_SLOT = keccak256("admin");

    IHubToken public immutable token;
    uint256 public immutable localChainId;
    /// @notice Governs routes, validators and limits. Belongs behind a Timelock.
    address public admin;
    /// @notice May pause a route and cancel a proposal, nothing else. Starts on the administrator; move it to an
    ///         emergency Safe, which can act in one transaction instead of waiting out a Timelock.
    address public guardian;
    uint256 public nonce;
    uint256 public totalLocked;
    /// @dev Sum of `supply` over all chains: the most XFN that can exist outside this one.
    uint256 public remoteSupply;
    uint64[] private _chains;
    mapping(uint64 chainId => ChainAccount) private _accounts;
    mapping(bytes32 routeId => Route) private _routes;
    /// @dev 1 for group A, 2 for group B. Keyed by epoch, so a new set needs no clean-up of the old one.
    mapping(bytes32 routeId => mapping(uint256 epoch => mapping(address => uint8))) private _group;
    mapping(bytes32 transferId => Deposit) private _deposits;
    mapping(bytes32 transferId => RegistryStatus) public registries;
    /// @dev At most one proposal of each kind for each chain or route; a new one replaces it.
    mapping(bytes32 slot => Proposal) public proposals;
    uint64 private _proposalEpoch;

    error NotAdmin();
    error NotAdminOrGuardian();
    error InvalidConfiguration();
    error InvalidTransfer();
    error InvalidAmount();
    error InvalidParty();
    error InvalidDeadline();
    error InvalidState();
    error InvalidReceipt();
    error InvalidCertificate();
    error InvalidSignature();
    error InvalidPreimage();
    error WrongChain();
    error UnknownRoute();
    error RouteReplaced(bytes32 activeRoute);
    error RoutePaused(bytes32 routeId);
    /// @dev The chain would send back more XFN than it can have. With honest validators this never happens.
    error SupplyExceeded(uint64 chainId, uint256 amount, uint256 supply);
    /// @dev Too much from one chain. A mint can be repeated once `available` has grown.
    error DailyLimitExceeded(uint64 chainId, uint256 amount, uint256 available);
    error NoProposal();
    error ProposalNotReady(uint48 readyAt);
    error ProposalExpired(uint48 expiredAt);

    /// @dev `arguments` are the ABI-encoded arguments of the function that activates it, to be repeated byte for byte.
    event Proposed(bytes32 indexed slot, bytes arguments, uint48 readyAt);
    event RouteOpened(
        bytes32 indexed routeId,
        uint64 indexed chainId,
        uint8 chainType,
        bytes32 bridge,
        bytes32 token,
        bytes32 replaced
    );
    event ValidatorsConfigured(
        bytes32 indexed routeId,
        uint256 indexed epoch,
        address[] groupA,
        address[] groupB,
        uint256 quorumA,
        uint256 quorumB
    );
    event LimitsUpdated(uint64 indexed chainId, uint256 addedSupply, uint256 dailyLimit);
    event SupplyLowered(uint64 indexed chainId, uint256 amount, uint256 supply);
    event ProposalCancelled(bytes32 indexed slot);
    /// @dev Every proposal of the previous administrator is void.
    event AdminChanged(address indexed previous, address indexed admin);
    event GuardianChanged(address indexed previous, address indexed guardian);
    event RoutePauseChanged(bytes32 indexed routeId, bool paused, address indexed account);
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
    event TransferRefunded(bytes32 indexed transferId, address indexed depositor, uint256 amount, bool wasProcessing);
    event RegistryCancelled(bytes32 indexed transferId, Receipt refundReceipt);
    event ExcessRecovered(address indexed recipient, uint256 amount);

    /// @dev A fork of this chain with another ID must not be able to use the hub's state.
    modifier onLocalChain() {
        if (block.chainid != localChainId) revert WrongChain();
        _;
    }

    modifier onlyAdmin() {
        if (msg.sender != admin) revert NotAdmin();
        _;
    }

    modifier onlyAdminOrGuardian() {
        if (msg.sender != admin && msg.sender != guardian) revert NotAdminOrGuardian();
        _;
    }

    /// @param initialAdmin Governance account; also the guardian until `setGuardian`.
    /// @param localToken The XFN token on this chain. It must appoint this contract as its bridge minter.
    constructor(address initialAdmin, address localToken) EIP712("FortisNet Interledger Bridge", "1") {
        if (initialAdmin == address(0) || localToken.code.length == 0 || block.chainid > type(uint64).max) {
            revert InvalidConfiguration();
        }
        (admin, guardian) = (initialAdmin, initialAdmin);
        emit AdminChanged(address(0), initialAdmin);
        emit GuardianChanged(address(0), initialAdmin);
        token = IHubToken(localToken);
        localChainId = block.chainid;
    }

    // ------------------------------------------------------------------------
    // SENDING FROM THIS CHAIN
    // ------------------------------------------------------------------------

    /// @notice Step 1: lock XFN here to send it to `recipient` on the chain `destinationChainId`. Nothing about the
    ///         transfer can be changed afterwards. If it is not processed by `refundAfter`, anyone can return it to you.
    /// @param recipient The account there, encoded for that chain's type; see `ChainTypes`.
    /// @param minimumRecipientAmount Least the recipient accepts after the other chain's bridge fee.
    /// @param hashlock SHA-256 of a random 32-byte secret of yours. Nothing is burned until you reveal it.
    function lockForBridge(
        uint64 destinationChainId,
        bytes32 recipient,
        uint256 amount,
        uint256 minimumRecipientAmount,
        bytes32 hashlock,
        uint64 refundAfter,
        uint64 burnBefore
    ) external nonReentrant onLocalChain returns (bytes32 id) {
        bytes32 routeId = _accounts[destinationChainId].activeRoute;
        Route storage route = _openRoute(routeId);
        if (amount == 0 || minimumRecipientAmount > amount) revert InvalidAmount();
        // The other bridge refuses its own address and its token's as recipients, so refuse them before anything is locked.
        if (
            !ChainTypes.isValidParty(recipient, route.chainType) || recipient == route.bridge
                || recipient == route.token
        ) {
            revert InvalidParty();
        }
        if (hashlock == bytes32(0)) revert InvalidPreimage();
        if (refundAfter <= block.timestamp || burnBefore <= refundAfter) revert InvalidDeadline();

        uint256 balance = token.balanceOf(address(this));
        IERC20(address(token)).safeTransferFrom(msg.sender, address(this), amount);
        // As the token's bridge minter the hub pays no transfer fee. Before its appointment it would, and could not burn.
        if (token.balanceOf(address(this)) - balance != amount) revert InvalidAmount();

        Deposit memory deposit = Deposit({
            status: DepositStatus.Locked,
            refundAfter: refundAfter,
            burnBefore: burnBefore,
            depositor: msg.sender,
            amount: amount.toUint128(),
            minimumRecipientAmount: minimumRecipientAmount.toUint128(),
            routeId: routeId,
            recipient: recipient,
            hashlock: hashlock,
            nonce: nonce++,
            registryReceiptHash: bytes32(0)
        });
        Transfer memory transfer = _outgoing(deposit);
        id = computeTransferId(transfer);
        _deposits[id] = deposit;
        totalLocked += amount;
        emit TransferLocked(id, transfer);
    }

    /// @notice Step 3: record that group A saw the transfer registered on the other chain. From here it can be returned
    ///         only after `burnBefore`, and only if it was not burned.
    function markProcessing(bytes32 id, Receipt calldata registryReceipt, Certificate calldata certificate)
        external
        onLocalChain
    {
        Deposit storage deposit = _deposits[id];
        if (deposit.status != DepositStatus.Locked) revert InvalidState();
        if (block.timestamp >= deposit.refundAfter) revert InvalidDeadline();
        _validateReceipt(registryReceipt);
        _openRoute(deposit.routeId);
        bytes32 evidenceHash = keccak256(abi.encode(registryReceipt));
        _authorize(deposit.routeId, REGISTRY_FINALIZED, id, evidenceHash, certificate, true, false);
        deposit.status = DepositStatus.Processing;
        deposit.registryReceiptHash = evidenceHash;
        emit TransferProcessing(id, registryReceipt);
    }

    /// @notice Step 4: burn the locked XFN, with the sender's secret and group B's permission. The other chain may then
    ///         send back that much more.
    function burnTransfer(bytes32 id, bytes32 preimage, Certificate calldata certificate)
        external
        nonReentrant
        onLocalChain
    {
        Deposit storage deposit = _deposits[id];
        if (deposit.status != DepositStatus.Processing) revert InvalidState();
        if (block.timestamp >= deposit.burnBefore) revert InvalidDeadline();
        if (sha256(abi.encodePacked(preimage)) != deposit.hashlock) revert InvalidPreimage();
        Route storage route = _openRoute(deposit.routeId);
        _authorize(deposit.routeId, AUTHORIZE_BURN, id, deposit.registryReceiptHash, certificate, false, true);
        deposit.status = DepositStatus.Burned;
        uint128 amount = deposit.amount;
        totalLocked -= amount;
        ChainAccount storage account = _accounts[route.chainId];
        account.supply += amount;
        remoteSupply += amount;
        // What leaves may come back, so nobody can use up a chain's limit by sending the same XFN to and fro.
        uint256 available = uint256(availableToday(route.chainId)) + amount;
        account.allowance = available < account.dailyLimit ? uint128(available) : account.dailyLimit;
        account.usedAt = uint48(block.timestamp);
        token.burnForBridge(id, route.chainId, amount);
        emit TransferBurned(id, amount, token.totalSupply(), deposit.registryReceiptHash);
    }

    /// @notice Return a transfer that was not processed by `refundAfter` to its sender. Anyone may call, always.
    function refundDeposit(bytes32 id) external nonReentrant onLocalChain {
        if (_deposits[id].status != DepositStatus.Locked) revert InvalidState();
        if (block.timestamp < _deposits[id].refundAfter) revert InvalidDeadline();
        _refund(id, false);
    }

    /// @notice Return a processed transfer that was not burned by `burnBefore` to its sender. Anyone may call, always.
    function cancelProcessing(bytes32 id) external nonReentrant onLocalChain {
        if (_deposits[id].status != DepositStatus.Processing) revert InvalidState();
        if (block.timestamp < _deposits[id].burnBefore) revert InvalidDeadline();
        _refund(id, true);
    }

    function _refund(bytes32 id, bool wasProcessing) private {
        Deposit storage deposit = _deposits[id];
        deposit.status = wasProcessing ? DepositStatus.Cancelled : DepositStatus.Refunded;
        (address depositor, uint256 amount) = (deposit.depositor, deposit.amount);
        totalLocked -= amount;
        IERC20(address(token)).safeTransfer(depositor, amount);
        emit TransferRefunded(id, depositor, amount, wasProcessing);
    }

    // ------------------------------------------------------------------------
    // ARRIVING ON THIS CHAIN
    // ------------------------------------------------------------------------

    /// @notice Step 2: record a transfer that group A saw locked on another chain. This never authorizes a mint.
    /// @dev It is the last step before the source can burn. So whatever would later stop the mint is refused here, where
    ///      the sender still gets a refund.
    function registerTransfer(Transfer calldata transfer, Receipt calldata receipt, Certificate calldata certificate)
        external
        onLocalChain
    {
        bytes32 routeId = _validateIncoming(transfer);
        ChainAccount storage account = _accounts[_openRoute(routeId).chainId];
        if (account.activeRoute != routeId) revert RouteReplaced(account.activeRoute);
        if (block.timestamp >= transfer.refundAfter) revert InvalidDeadline();
        if (transfer.amount > token.getMaxBridgeMintAmount()) revert InvalidAmount();
        if (transfer.amount > account.supply) {
            revert SupplyExceeded(uint64(transfer.sourceChainId), transfer.amount, account.supply);
        }
        // Against the whole limit, not what is left of it today: that much will be available again within a day.
        if (transfer.amount > account.dailyLimit) {
            revert DailyLimitExceeded(uint64(transfer.sourceChainId), transfer.amount, account.dailyLimit);
        }
        _validateReceipt(receipt);
        bytes32 id = computeTransferId(transfer);
        if (registries[id] != RegistryStatus.None) revert InvalidState();
        _authorize(routeId, LOCK_FINALIZED, id, keccak256(abi.encode(receipt)), certificate, true, false);
        registries[id] = RegistryStatus.AwaitingBurn;
        emit TransferRegistered(id, msg.sender, receipt);
    }

    /// @notice Step 5: mint to the recipient, once both groups saw the burn on the other chain. There is no deadline.
    function mintFromBurn(Transfer calldata transfer, BurnEvidence calldata evidence, Certificate calldata certificate)
        external
        nonReentrant
        onLocalChain
    {
        bytes32 routeId = _validateIncoming(transfer);
        uint64 chainId = _openRoute(routeId).chainId;
        _validateReceipt(evidence.receipt);
        bytes32 id = computeTransferId(transfer);
        if (registries[id] != RegistryStatus.AwaitingBurn) revert InvalidState();
        _authorize(routeId, BURN_FINALIZED, id, keccak256(abi.encode(evidence)), certificate, true, true);
        registries[id] = RegistryStatus.Minted;
        _takeFrom(chainId, transfer.amount.toUint128());
        _mint(id, chainId, transfer, evidence);
    }

    /// @dev Apart from `mintFromBurn` because the compiler runs out of stack otherwise.
    function _mint(bytes32 id, uint64 chainId, Transfer calldata transfer, BurnEvidence calldata evidence) private {
        address recipient = ChainTypes.toEvmAddress(transfer.recipient);
        (uint128 recipientAmount, uint128 feeAmount) = token.mintForBridge(
            id,
            chainId,
            evidence.receipt.transactionReference,
            evidence.receipt.index.toUint32(),
            recipient,
            uint128(transfer.amount),
            uint128(transfer.minimumRecipientAmount) // At most the amount, which fits.
        );
        emit TransferMinted(id, recipient, transfer.amount, recipientAmount, feeAmount, evidence);
    }

    /// @notice Close the registration of a transfer that the other chain returned to its sender. Moves no XFN.
    function cancelRegistration(Transfer calldata transfer, Receipt calldata receipt, Certificate calldata certificate)
        external
        onLocalChain
    {
        bytes32 routeId = _validateIncoming(transfer);
        _validateReceipt(receipt);
        bytes32 id = computeTransferId(transfer);
        if (registries[id] != RegistryStatus.AwaitingBurn) revert InvalidState();
        // Until then the source can still burn.
        if (block.timestamp < transfer.burnBefore) revert InvalidDeadline();
        _authorize(routeId, REFUND_FINALIZED, id, keccak256(abi.encode(receipt)), certificate, true, true);
        registries[id] = RegistryStatus.Cancelled;
        emit RegistryCancelled(id, receipt);
    }

    /// @dev Count XFN that comes back from a chain against what the chain can have and against its daily limit.
    function _takeFrom(uint64 chainId, uint128 amount) private {
        ChainAccount storage account = _accounts[chainId];
        if (amount > account.supply) revert SupplyExceeded(chainId, amount, account.supply);
        uint128 available = availableToday(chainId);
        if (amount > available) revert DailyLimitExceeded(chainId, amount, available);
        account.supply -= amount;
        remoteSupply -= amount;
        account.allowance = available - amount;
        account.usedAt = uint48(block.timestamp);
    }

    // ------------------------------------------------------------------------
    // GOVERNANCE
    // ------------------------------------------------------------------------

    /// @notice Propose a route to a chain, or a new bridge on a chain that already has one. After `CONFIG_DELAY` anyone
    ///         can open it. The chain must be registered on the token.
    /// @dev Nothing here can check addresses on another chain. Verify them there while the proposal waits.
    function proposeRoute(RouteConfig calldata config) external onlyAdmin onLocalChain {
        _checkRoute(config);
        _propose(routeSlot(config.chainId));
    }

    /// @notice Open the proposed route, with the same values. A route it replaces takes no new transfers from then on.
    function activateRoute(RouteConfig calldata config) external onLocalChain {
        _take(routeSlot(config.chainId));
        uint8 chainType = _checkRoute(config);
        bytes32 routeId = routeIdOf(config.chainId, config.bridge);
        Route storage route = _routes[routeId];
        route.chainId = config.chainId;
        route.chainType = chainType;
        route.bridge = config.bridge;
        route.token = config.token;
        ChainAccount storage account = _accounts[config.chainId];
        bytes32 replaced = account.activeRoute;
        if (replaced == bytes32(0)) _chains.push(config.chainId);
        account.activeRoute = routeId;
        emit RouteOpened(routeId, config.chainId, chainType, config.bridge, config.token, replaced);
        _setValidators(routeId, config.validators);
        _setLimits(config.chainId, config.limits);
    }

    /// @notice Propose new validators for a route. Certificates of the old ones are void once they are activated;
    ///         transfers are not, and are simply attested again.
    function proposeValidators(bytes32 routeId, ValidatorConfig calldata config) external onlyAdmin onLocalChain {
        _existing(routeId);
        _checkValidators(config);
        _propose(validatorsSlot(routeId));
    }

    /// @notice Install the proposed validators, with the same values.
    function activateValidators(bytes32 routeId, ValidatorConfig calldata config) external onLocalChain {
        _take(validatorsSlot(routeId));
        _setValidators(routeId, config);
    }

    /// @notice Propose another daily limit for a chain, or declare more XFN that was created there without the hub.
    function proposeLimits(uint64 chainId, ChainLimits calldata limits) external onlyAdmin onLocalChain {
        if (_accounts[chainId].activeRoute == bytes32(0)) revert UnknownRoute();
        _checkLimits(limits);
        _propose(limitsSlot(chainId));
    }

    /// @notice Apply the proposed limits, with the same values.
    function activateLimits(uint64 chainId, ChainLimits calldata limits) external onLocalChain {
        _take(limitsSlot(chainId));
        _checkLimits(limits);
        _setLimits(chainId, limits);
    }

    /// @notice Lower a chain's daily limit at once. A proposal to raise it is dropped.
    function lowerDailyLimit(uint64 chainId, uint128 dailyLimit) external onlyAdmin {
        if (dailyLimit == 0 || dailyLimit >= _accounts[chainId].dailyLimit) revert InvalidConfiguration();
        delete proposals[limitsSlot(chainId)];
        _setLimits(chainId, ChainLimits(0, dailyLimit));
    }

    /// @notice Lower what a chain may send back by `amount`, at once. A proposal to raise it is dropped.
    /// @dev Corrects a declaration that was too high, or takes back credit. Only `proposeLimits` can raise it again. XFN
    ///      that is burned there but not minted here yet waits if it no longer fits.
    function lowerSupply(uint64 chainId, uint128 amount) external onlyAdmin {
        ChainAccount storage account = _accounts[chainId];
        if (amount == 0) revert InvalidAmount();
        if (amount > account.supply) revert SupplyExceeded(chainId, amount, account.supply);
        delete proposals[limitsSlot(chainId)];
        account.supply -= amount;
        remoteSupply -= amount;
        emit SupplyLowered(chainId, amount, account.supply);
    }

    /// @notice Stop a route at once, without touching any other. Refunds to senders on this chain still work, and what was
    ///         burned on the other chain can be minted once the route is open again.
    function pauseRoute(bytes32 routeId) external onlyAdminOrGuardian {
        _existing(routeId).paused = true;
        emit RoutePauseChanged(routeId, true, msg.sender);
    }

    function unpauseRoute(bytes32 routeId) external onlyAdmin {
        _existing(routeId).paused = false;
        emit RoutePauseChanged(routeId, false, msg.sender);
    }

    /// @notice Drop a proposal. `slot` is `ADMIN_SLOT` or from `routeSlot`, `validatorsSlot` or `limitsSlot`.
    function cancelProposal(bytes32 slot) external onlyAdminOrGuardian {
        if (proposals[slot].readyAt == 0) revert NoProposal();
        delete proposals[slot];
        emit ProposalCancelled(slot);
    }

    /// @notice Return XFN that was sent to this contract by mistake. Locked transfers are out of its reach.
    function recoverExcess(address recipient) external onlyAdmin onLocalChain nonReentrant {
        if (recipient == address(0) || recipient == address(this)) revert InvalidParty();
        uint256 excess = token.balanceOf(address(this)) - totalLocked;
        if (excess == 0) revert InvalidAmount();
        IERC20(address(token)).safeTransfer(recipient, excess);
        emit ExcessRecovered(recipient, excess);
    }

    /// @notice Propose another administrator, who takes over by calling `activateAdmin` after `CONFIG_DELAY`.
    function proposeAdmin(address newAdmin) external onlyAdmin {
        if (newAdmin == address(0) || newAdmin == admin) revert InvalidConfiguration();
        _propose(ADMIN_SLOT);
    }

    /// @notice Become the administrator. Voids every proposal of the previous one, and makes you the guardian if that was
    ///         the previous one too.
    /// @dev Only the new administrator may call, which proves that somebody controls the address.
    function activateAdmin(address newAdmin) external {
        _take(ADMIN_SLOT);
        if (msg.sender != newAdmin) revert NotAdmin();
        address previous = admin;
        admin = newAdmin;
        ++_proposalEpoch;
        emit AdminChanged(previous, newAdmin);
        if (guardian == previous) _setGuardian(newAdmin);
    }

    /// @notice Appoint the guardian. The zero address leaves the administrator alone with its powers.
    function setGuardian(address newGuardian) external onlyAdmin {
        _setGuardian(newGuardian);
    }

    function _setGuardian(address newGuardian) private {
        emit GuardianChanged(guardian, newGuardian);
        guardian = newGuardian;
    }

    /// @dev A proposal is the arguments of the call that makes it. The call that activates it has the same ones.
    function _propose(bytes32 slot) private {
        uint48 readyAt = uint48(block.timestamp) + CONFIG_DELAY;
        proposals[slot] = Proposal(keccak256(msg.data[4:]), readyAt, _proposalEpoch);
        emit Proposed(slot, msg.data[4:], readyAt);
    }

    function _take(bytes32 slot) private {
        Proposal memory proposal = proposals[slot];
        if (proposal.readyAt == 0 || proposal.epoch != _proposalEpoch || proposal.content != keccak256(msg.data[4:])) {
            revert NoProposal();
        }
        if (block.timestamp < proposal.readyAt) revert ProposalNotReady(proposal.readyAt);
        uint48 expiresAt = proposal.readyAt + PROPOSAL_WINDOW;
        if (block.timestamp > expiresAt) revert ProposalExpired(expiresAt);
        delete proposals[slot];
    }

    /// @dev Checked when proposed and again when activated, as the token's registry or other routes may have changed.
    function _checkRoute(RouteConfig calldata config) private view returns (uint8 chainType) {
        // Also refuses zero and this chain, which the token never registers.
        chainType = token.getChainType(config.chainId);
        if (
            !ChainTypes.isValidParty(config.bridge, chainType) || !ChainTypes.isValidParty(config.token, chainType)
                || _routes[routeIdOf(config.chainId, config.bridge)].epoch != 0
        ) revert InvalidConfiguration();
        _checkValidators(config.validators);
        _checkLimits(config.limits);
    }

    function _checkLimits(ChainLimits memory limits) private view {
        if (
            limits.dailyLimit == 0 || limits.dailyLimit > MAX_SUPPLY || limits.addedSupply > MAX_SUPPLY
                || token.totalSupply() + remoteSupply + limits.addedSupply > MAX_SUPPLY
        ) revert InvalidConfiguration();
    }

    function _setLimits(uint64 chainId, ChainLimits memory limits) private {
        ChainAccount storage account = _accounts[chainId];
        uint128 newLimit = uint128(limits.dailyLimit);
        // A new chain starts with its whole limit. After a change, what was used today stays used.
        uint128 available = availableToday(chainId);
        uint128 used = account.dailyLimit - available;
        account.allowance = newLimit > used ? newLimit - used : 0;
        account.usedAt = uint48(block.timestamp);
        account.dailyLimit = newLimit;
        account.supply += uint128(limits.addedSupply);
        remoteSupply += limits.addedSupply;
        emit LimitsUpdated(chainId, limits.addedSupply, newLimit);
    }

    function _checkValidators(ValidatorConfig calldata config) private pure {
        uint256 countA = config.groupA.length;
        uint256 total = countA + config.groupB.length;
        if (
            config.quorumA == 0 || config.quorumA > countA || config.quorumB == 0
                || config.quorumB > config.groupB.length || countA > MAX_VALIDATORS_PER_GROUP
                || config.groupB.length > MAX_VALIDATORS_PER_GROUP
        ) revert InvalidConfiguration();
        for (uint256 i; i < total; ++i) {
            address member = i < countA ? config.groupA[i] : config.groupB[i - countA];
            if (member == address(0)) revert InvalidConfiguration();
            for (uint256 j = i + 1; j < total; ++j) {
                if (member == (j < countA ? config.groupA[j] : config.groupB[j - countA])) {
                    revert InvalidConfiguration();
                }
            }
        }
    }

    function _setValidators(bytes32 routeId, ValidatorConfig calldata config) private {
        Route storage route = _routes[routeId];
        uint64 epoch = ++route.epoch;
        mapping(address => uint8) storage group = _group[routeId][epoch];
        for (uint256 i; i < config.groupA.length; ++i) {
            group[config.groupA[i]] = 1;
        }
        for (uint256 i; i < config.groupB.length; ++i) {
            group[config.groupB[i]] = 2;
        }
        route.groupA = config.groupA;
        route.groupB = config.groupB;
        route.quorumA = uint16(config.quorumA);
        route.quorumB = uint16(config.quorumB);
        emit ValidatorsConfigured(routeId, epoch, config.groupA, config.groupB, config.quorumA, config.quorumB);
    }

    // ------------------------------------------------------------------------
    // READING
    // ------------------------------------------------------------------------

    /// @notice The ID of a transfer; identical on both chains.
    function computeTransferId(Transfer memory transfer) public pure returns (bytes32) {
        return keccak256(abi.encode(BRIDGE_TRANSFER_V1, transfer));
    }

    /// @notice The EIP-712 digest validators sign for one step of a transfer. `epoch` is that of the transfer's route.
    function attestationDigest(bytes32 stage, bytes32 id, bytes32 evidenceHash, uint256 epoch, uint64 validUntil)
        public
        view
        returns (bytes32)
    {
        return _hashTypedDataV4(keccak256(abi.encode(ATTESTATION_TYPEHASH, stage, id, evidenceHash, epoch, validUntil)));
    }

    function routeIdOf(uint64 chainId, bytes32 bridge) public pure returns (bytes32) {
        return keccak256(abi.encode(chainId, bridge));
    }

    function routeSlot(uint64 chainId) public pure returns (bytes32) {
        return keccak256(abi.encode("route", chainId));
    }

    function validatorsSlot(bytes32 routeId) public pure returns (bytes32) {
        return keccak256(abi.encode("validators", routeId));
    }

    function limitsSlot(uint64 chainId) public pure returns (bytes32) {
        return keccak256(abi.encode("limits", chainId));
    }

    /// @notice Every chain that has or had a route.
    function chains() external view returns (uint64[] memory) {
        return _chains;
    }

    function getChain(uint64 chainId) external view returns (ChainAccount memory) {
        return _accounts[chainId];
    }

    function getRoute(bytes32 routeId) external view returns (Route memory) {
        return _routes[routeId];
    }

    /// @notice How much XFN may arrive from a chain right now.
    function availableToday(uint64 chainId) public view returns (uint128) {
        ChainAccount storage account = _accounts[chainId];
        uint256 limit = account.dailyLimit;
        uint256 available = account.allowance + limit * (block.timestamp - account.usedAt) / 1 days;
        return uint128(available < limit ? available : limit);
    }

    /// @notice A transfer locked on this chain: its fields, its state and the receipt hash that group B has to sign.
    function getDeposit(bytes32 id)
        external
        view
        returns (DepositStatus status, bytes32 registryReceiptHash, Transfer memory transfer)
    {
        Deposit memory deposit = _deposits[id];
        if (deposit.status != DepositStatus.None) transfer = _outgoing(deposit);
        return (deposit.status, deposit.registryReceiptHash, transfer);
    }

    // ------------------------------------------------------------------------
    // CHECKS
    // ------------------------------------------------------------------------

    /// @dev The route of a deposit never changes, so this gives the same fields for as long as the deposit exists.
    function _outgoing(Deposit memory deposit) private view returns (Transfer memory) {
        Route storage route = _routes[deposit.routeId];
        return Transfer({
            sourceChainId: localChainId,
            sourceBridge: ChainTypes.evmParty(address(this)),
            sourceToken: ChainTypes.evmParty(address(token)),
            destinationChainId: route.chainId,
            destinationBridge: route.bridge,
            destinationToken: route.token,
            nonce: deposit.nonce,
            depositor: ChainTypes.evmParty(deposit.depositor),
            recipient: deposit.recipient,
            amount: deposit.amount,
            minimumRecipientAmount: deposit.minimumRecipientAmount,
            hashlock: deposit.hashlock,
            refundAfter: deposit.refundAfter,
            burnBefore: deposit.burnBefore
        });
    }

    function _existing(bytes32 routeId) private view returns (Route storage route) {
        route = _routes[routeId];
        if (route.epoch == 0) revert UnknownRoute();
    }

    function _openRoute(bytes32 routeId) private view returns (Route storage route) {
        route = _existing(routeId);
        if (route.paused) revert RoutePaused(routeId);
    }

    /// @dev Finds the route by the transfer's own source, then checks everything else against it.
    function _validateIncoming(Transfer calldata transfer) private view returns (bytes32 routeId) {
        if (transfer.sourceChainId > type(uint64).max) revert InvalidTransfer();
        routeId = routeIdOf(uint64(transfer.sourceChainId), transfer.sourceBridge);
        Route storage route = _existing(routeId);
        bytes32 self = ChainTypes.evmParty(address(this));
        bytes32 localToken = ChainTypes.evmParty(address(token));
        if (
            transfer.sourceToken != route.token || transfer.destinationChainId != localChainId
                || transfer.destinationBridge != self || transfer.destinationToken != localToken
                || !ChainTypes.isEvmParty(transfer.recipient) || transfer.recipient == self
                || transfer.recipient == localToken || !ChainTypes.isValidParty(transfer.depositor, route.chainType)
                || transfer.amount == 0 || transfer.minimumRecipientAmount > transfer.amount
                || transfer.hashlock == bytes32(0) || transfer.refundAfter == 0
                || transfer.burnBefore <= transfer.refundAfter
        ) revert InvalidTransfer();
    }

    function _validateReceipt(Receipt calldata receipt) private pure {
        if (receipt.transactionReference == bytes32(0) || receipt.blockHash == bytes32(0) || receipt.blockNumber == 0) {
            revert InvalidReceipt();
        }
    }

    function _authorize(
        bytes32 routeId,
        bytes32 stage,
        bytes32 id,
        bytes32 evidenceHash,
        Certificate calldata certificate,
        bool requireA,
        bool requireB
    ) private view {
        Route storage route = _routes[routeId];
        uint256 epoch = route.epoch;
        if (certificate.epoch != epoch || block.timestamp > certificate.validUntil) revert InvalidCertificate();
        bytes32 digest = attestationDigest(stage, id, evidenceHash, epoch, certificate.validUntil);
        mapping(address => uint8) storage group = _group[routeId][epoch];
        if (requireA) _verifyGroup(digest, certificate.signaturesA, group, 1, route.quorumA);
        if (requireB) _verifyGroup(digest, certificate.signaturesB, group, 2, route.quorumB);
    }

    function _verifyGroup(
        bytes32 digest,
        bytes[] calldata signatures,
        mapping(address => uint8) storage group,
        uint8 number,
        uint256 quorum
    ) private view {
        if (signatures.length != quorum) revert InvalidCertificate();
        address previous;
        for (uint256 i; i < signatures.length; ++i) {
            address signer = ECDSA.recover(digest, signatures[i]);
            if (signer <= previous || group[signer] != number) revert InvalidSignature();
            previous = signer;
        }
    }
}
