// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {FortisNetToken} from "../src/FortisNetToken.sol";
import {TokenConfig} from "./helpers/TokenConfig.sol";
import {ChainTypes} from "../src/ChainTypes.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

using TokenConfig for FortisNetToken;

contract InvariantBridgeMock {}

/// @dev Drives the token through randomized sequences of user and administrator actions. Every
///      entry point guards its own preconditions and returns early instead of reverting, because
///      the project runs invariants with `fail_on_revert = true`: an unexpected revert is itself a
///      finding. Ghost counters record what actually executed so a run that silently no-ops is
///      visible rather than passing vacuously.
contract TokenHandler is Test {
    FortisNetToken public token;
    address public treasury = makeAddr("invariantTreasury");
    address public bridge;

    /// @dev Every account that can hold a balance. Mint and transfer recipients are drawn from this
    ///      set so `_sumBalances` is exhaustive and can be compared against `totalSupply`.
    address[] public holders;

    /// @dev The genesis mint, deliberately close to the 2bn cap: on the genesis chain the whole supply
    ///      is minted at deployment, and leaving only 10M XFN of headroom means ordinary bridge
    ///      mints run into the cap within a few calls, so the cap path is exercised by the sequence
    ///      itself rather than only by the dedicated probe.
    uint256 public constant INITIAL_SUPPLY = 1_990_000_000 * 1e6;

    // Ghost accounting, maintained independently of the token.
    uint256 public ghostBridgeGrossMinted;
    uint256 public ghostBurned;
    uint256 public ghostBridgeRecipientPlusFee;

    // Ghost call counters, asserted non-zero at the end of the run.
    uint256 public callsTransfer;
    uint256 public callsTransferFrom;
    uint256 public callsBurn;
    uint256 public callsBridgeMint;
    uint256 public callsBridgeBurn;
    uint256 public callsFeeChange;
    uint256 public callsBlockedAttempt;

    /// @dev Set if a mint that would exceed the local cap ever succeeded. Guarding the handler
    ///      against forbidden calls keeps the run revert-free but makes the corresponding invariant
    ///      vacuous, so forbidden calls are attempted deliberately and their failure is recorded.
    bool public capBreached;

    /// @dev Set if a bridge mint past the per-transaction limit, or a replay of an already-minted
    ///      transfer ID or source burn, ever succeeded.
    bool public bridgeGuardBreached;

    bytes32 private _lastTransferId;
    bytes32 private _lastBurnHash;
    uint32 private _lastLogIndex;

    uint256 private _bridgeNonce;

    constructor() {
        holders.push(makeAddr("alice"));
        holders.push(makeAddr("bob"));
        holders.push(makeAddr("carol"));
        holders.push(makeAddr("dave"));

        token = new FortisNetToken(address(this), INITIAL_SUPPLY);
        token.transfer(holders[0], INITIAL_SUPPLY);
        bridge = address(new InvariantBridgeMock());
        token.appointBridgeMinter(bridge);
        token.registerChainAfterDelay(1, ChainTypes.EVM);

        // The administrator holds FEE_EXEMPT_ROLE, so keep it out of the ordinary transfer set to
        // avoid quietly suppressing the fee path. It still appears in the balance sum.
        holders.push(treasury);
        holders.push(address(token));
        holders.push(bridge);
        holders.push(address(this));
    }

    function _holder(uint256 seed) private view returns (address) {
        return holders[seed % holders.length];
    }

    /// @dev Only the four EOAs act as senders/recipients of ordinary transfers.
    function _actor(uint256 seed) private view returns (address) {
        return holders[seed % 4];
    }

    /// @dev Written defensively: if a mutation or regression lets supply pass the cap, this returns
    ///      zero instead of panicking on underflow and masking the real failure.
    function _headroom() private view returns (uint256) {
        uint256 supply = token.totalSupply();
        uint256 cap = token.MAX_SUPPLY();
        return supply >= cap ? 0 : cap - supply;
    }

    function sumBalances() external view returns (uint256 total) {
        for (uint256 i; i < holders.length; ++i) {
            total += token.balanceOf(holders[i]);
        }
    }

    function holderCount() external view returns (uint256) {
        return holders.length;
    }

    // ------------------------------------------------------------------
    // USER ACTIONS
    // ------------------------------------------------------------------

    function transfer(uint256 fromSeed, uint256 toSeed, uint256 amountSeed) external {
        address from = _actor(fromSeed);
        address to = _actor(toSeed);
        if (from == to) return;
        uint256 balance = token.balanceOf(from);
        if (balance == 0) return;
        uint256 amount = bound(amountSeed, 1, balance);

        (uint256 expectedNet, uint256 expectedFee) = token.quoteTransfer(from, to, amount);
        uint256 fromBefore = balance;
        uint256 toBefore = token.balanceOf(to);
        uint256 treasuryBefore = token.balanceOf(treasury);

        vm.prank(from);
        token.transfer(to, amount);
        ++callsTransfer;

        // Value conservation across the fee split, checked at the point of the call.
        assertEq(token.balanceOf(from), fromBefore - amount, "sender must be debited the gross amount");
        assertEq(token.balanceOf(to), toBefore + expectedNet, "recipient must receive the quoted net");
        if (to != treasury && from != treasury) {
            assertEq(token.balanceOf(treasury), treasuryBefore + expectedFee, "treasury must receive the quoted fee");
        }
        assertEq(expectedNet + expectedFee, amount, "net + fee must equal gross");
    }

    function transferFrom(uint256 ownerSeed, uint256 spenderSeed, uint256 toSeed, uint256 amountSeed) external {
        address owner = _actor(ownerSeed);
        address spender = _actor(spenderSeed);
        address to = _actor(toSeed);
        if (owner == to) return;
        uint256 balance = token.balanceOf(owner);
        if (balance == 0) return;
        uint256 amount = bound(amountSeed, 1, balance);

        vm.prank(owner);
        token.approve(spender, amount);

        (uint256 expectedNet,) = token.quoteTransfer(owner, to, amount);
        uint256 toBefore = token.balanceOf(to);

        vm.prank(spender);
        token.transferFrom(owner, to, amount);
        ++callsTransferFrom;

        assertEq(token.allowance(owner, spender), 0, "allowance is spent at the gross amount");
        assertEq(token.balanceOf(to), toBefore + expectedNet, "recipient must receive the quoted net");
    }

    function burn(uint256 fromSeed, uint256 amountSeed) external {
        address from = _actor(fromSeed);
        uint256 balance = token.balanceOf(from);
        if (balance == 0) return;
        uint256 amount = bound(amountSeed, 1, balance);

        vm.prank(from);
        token.burn(amount);
        ghostBurned += amount;
        ++callsBurn;
    }

    function burnFrom(uint256 ownerSeed, uint256 spenderSeed, uint256 amountSeed) external {
        address owner = _actor(ownerSeed);
        address spender = _actor(spenderSeed);
        uint256 balance = token.balanceOf(owner);
        if (balance == 0) return;
        uint256 amount = bound(amountSeed, 1, balance);

        vm.prank(owner);
        token.approve(spender, amount);
        vm.prank(spender);
        token.burnFrom(owner, amount);
        ghostBurned += amount;
        ++callsBurn;
    }

    /// @dev Deliberately attempts a bridge mint one unit past the local cap. `bridgeMint` bounds
    ///      itself to the remaining headroom, which would leave the cap check untested. Only attempted
    ///      when the per-transaction limit would allow the amount, so a rejection is attributable to
    ///      the cap rather than to the limit.
    function attemptOverCapBridgeMint(uint256 toSeed) external {
        address to = _actor(toSeed);
        if (token.isBridgePaused()) return;
        uint256 gross = _headroom() + 1;
        if (gross > token.getMaxBridgeMintAmount() || gross > type(uint128).max) return;

        uint256 nonce = ++_bridgeNonce;
        vm.prank(bridge);
        try token.mintForBridge(
            keccak256(abi.encode("overcap", nonce)),
            1,
            keccak256(abi.encode("overcapburn", nonce)),
            uint32(nonce),
            to,
            uint128(gross),
            0
        ) {
            capBreached = true;
        } catch {
            ++callsBlockedAttempt;
        }
    }

    /// @dev Deliberately attempts a bridge mint past the per-transaction limit. `bridgeMint` bounds
    ///      itself to that limit, which would otherwise leave the check untested.
    function attemptOverLimitBridgeMint(uint256 toSeed) external {
        address to = _actor(toSeed);
        if (token.isBridgePaused()) return;
        uint256 limit = token.getMaxBridgeMintAmount();
        // Keep the attempt inside the cap and inside uint128, so a success would be attributable to
        // the per-transaction limit rather than to some other guard rejecting it first.
        if (limit >= type(uint128).max || limit + 1 > _headroom()) return;

        uint256 nonce = ++_bridgeNonce;
        vm.prank(bridge);
        try token.mintForBridge(
            keccak256(abi.encode("over", nonce)),
            1,
            keccak256(abi.encode("overburn", nonce)),
            uint32(nonce),
            to,
            uint128(limit + 1),
            0
        ) {
            bridgeGuardBreached = true;
        } catch {
            ++callsBlockedAttempt;
        }
    }

    /// @dev Deliberately replays an already-minted transfer. `sameBurn` selects which guard is
    ///      probed: the source-burn key with a fresh transfer ID, or the transfer ID with fresh
    ///      burn evidence.
    function attemptBridgeReplay(uint256 toSeed, bool sameBurn) external {
        address to = _actor(toSeed);
        if (_lastTransferId == bytes32(0)) return;
        if (token.isBridgePaused()) return;
        if (_headroom() == 0 || token.getMaxBridgeMintAmount() == 0) return;

        uint256 nonce = ++_bridgeNonce;
        bytes32 transferId = sameBurn ? keccak256(abi.encode("replay", nonce)) : _lastTransferId;
        bytes32 burnHash = sameBurn ? _lastBurnHash : keccak256(abi.encode("replayburn", nonce));
        uint32 logIndex = sameBurn ? _lastLogIndex : uint32(nonce);

        vm.prank(bridge);
        try token.mintForBridge(transferId, 1, burnHash, logIndex, to, 1, 0) {
            bridgeGuardBreached = true;
        } catch {
            ++callsBlockedAttempt;
        }
    }

    // ------------------------------------------------------------------
    // ISSUANCE
    // ------------------------------------------------------------------

    function bridgeMint(uint256 toSeed, uint256 amountSeed) external {
        address to = _holder(toSeed);
        if (token.isBridgePaused()) return;
        // `mintForBridge` refuses the token itself as a recipient.
        if (to == address(0) || to == address(token)) return;
        uint256 headroom = _headroom();
        uint256 ceiling = token.getMaxBridgeMintAmount();
        if (ceiling > headroom) ceiling = headroom;
        if (ceiling > type(uint128).max) ceiling = type(uint128).max;
        if (ceiling == 0) return;
        uint128 gross = uint128(bound(amountSeed, 1, ceiling));

        uint256 nonce = ++_bridgeNonce;
        vm.prank(bridge);
        (uint128 recipientAmount, uint128 feeAmount) = token.mintForBridge(
            keccak256(abi.encode("transfer", nonce)),
            1,
            keccak256(abi.encode("burn", nonce)),
            uint32(nonce),
            to,
            gross,
            0
        );
        _lastTransferId = keccak256(abi.encode("transfer", nonce));
        _lastBurnHash = keccak256(abi.encode("burn", nonce));
        _lastLogIndex = uint32(nonce);
        ghostBridgeGrossMinted += gross;
        ghostBridgeRecipientPlusFee += uint256(recipientAmount) + feeAmount;
        ++callsBridgeMint;

        assertEq(uint256(recipientAmount) + feeAmount, gross, "bridge mint must split the gross amount exactly");
    }

    /// @dev Outbound bridge burn from the bridge's own balance. Deliberately not skipped while the
    ///      bridge is paused: `burnForBridge` is specified to ignore `pauseBridge`, so a revert here
    ///      under that pause would be a real finding rather than a handler gap.
    function bridgeBurn(uint256 amountSeed) external {
        uint256 balance = token.balanceOf(bridge);
        if (balance == 0) return;
        // A balance is bounded by the local cap, which is far below `uint128`.
        uint128 amount = uint128(bound(amountSeed, 1, balance));

        uint256 nonce = ++_bridgeNonce;
        vm.prank(bridge);
        token.burnForBridge(keccak256(abi.encode("outbound", nonce)), 1, amount);
        ghostBurned += amount;
        ++callsBridgeBurn;
    }

    // ------------------------------------------------------------------
    // ADMINISTRATION
    // ------------------------------------------------------------------

    function setTreasury(bool clear) external {
        if (clear) {
            if (token.getTransferFee() != 0 || token.getBridgeFee() != 0) return;
            token.setTreasury(address(0));
        } else {
            if (token.getTreasury() == treasury) return;
            token.setTreasury(treasury);
        }
    }

    function setTransferFee(uint256 feeSeed) external {
        uint256 fee = bound(feeSeed, 0, token.MAX_FEE_BPS());
        if (fee != 0 && token.getTreasury() == address(0)) return;
        token.setTransferFee(fee);
        ++callsFeeChange;
    }

    function setBridgeFee(uint256 feeSeed) external {
        uint256 fee = bound(feeSeed, 0, token.MAX_FEE_BPS());
        if (fee != 0 && token.getTreasury() == address(0)) return;
        token.setBridgeFee(fee);
        ++callsFeeChange;
    }

    /// @dev Lowering is instant; raising goes through the delayed proposal, which this handler waits
    ///      out on the spot so the sequence still explores high limits.
    function setMaxBridgeMintAmount(uint256 limitSeed) external {
        uint256 current = token.getMaxBridgeMintAmount();
        uint256 newLimit = bound(limitSeed, 1, token.MAX_SUPPLY());
        if (newLimit <= current) {
            token.setMaxBridgeMintAmount(newLimit);
        } else {
            token.raiseMaxBridgeMintAmount(newLimit);
        }
    }

    function pauseBridge(bool value) external {
        if (value) token.pauseBridge();
        else token.unpauseBridge();
    }

    function recoverFnt(uint256 toSeed, uint256 amountSeed) external {
        address to = _actor(toSeed);
        uint256 stuck = token.balanceOf(address(token));
        if (stuck == 0) return;

        token.recoverERC20(IERC20(address(token)), to, bound(amountSeed, 1, stuck));
    }
}

contract FortisNetTokenInvariantTest is StdInvariant, Test {
    // Deliberately literal rather than read back from the contract. These two numbers are the
    // published promise of the token — a 2 billion local cap and a 2% hardcoded fee ceiling that
    // "cannot be increased" — so asserting them against `token.MAX_SUPPLY()` / `token.MAX_FEE_BPS()`
    // would be a tautology that a change to either constant would silently satisfy.
    uint256 private constant SPEC_MAX_SUPPLY = 2_000_000_000 * 1e6;
    uint256 private constant SPEC_MAX_FEE_BPS = 200;

    TokenHandler private _handler;

    function setUp() public {
        _handler = new TokenHandler();
        bytes4[] memory selectors = new bytes4[](15);
        selectors[0] = TokenHandler.transfer.selector;
        selectors[1] = TokenHandler.transferFrom.selector;
        selectors[2] = TokenHandler.burn.selector;
        selectors[3] = TokenHandler.burnFrom.selector;
        selectors[4] = TokenHandler.bridgeMint.selector;
        selectors[5] = TokenHandler.setTreasury.selector;
        selectors[6] = TokenHandler.setTransferFee.selector;
        selectors[7] = TokenHandler.setBridgeFee.selector;
        selectors[8] = TokenHandler.setMaxBridgeMintAmount.selector;
        selectors[9] = TokenHandler.recoverFnt.selector;
        selectors[10] = TokenHandler.attemptOverCapBridgeMint.selector;
        selectors[11] = TokenHandler.attemptOverLimitBridgeMint.selector;
        selectors[12] = TokenHandler.attemptBridgeReplay.selector;
        selectors[13] = TokenHandler.bridgeBurn.selector;
        selectors[14] = TokenHandler.pauseBridge.selector;
        targetContract(address(_handler));
        targetSelector(FuzzSelector(address(_handler), selectors));
    }

    /// @notice Balances always sum to the reported total supply, and the total never exceeds the cap.
    function invariantSupplyMatchesBalancesAndRespectsCap() public view {
        FortisNetToken token = _handler.token();
        assertEq(_handler.sumBalances(), token.totalSupply(), "sum(balances) != totalSupply");
        assertEq(token.MAX_SUPPLY(), SPEC_MAX_SUPPLY, "the local cap constant itself changed");
        assertLe(token.totalSupply(), SPEC_MAX_SUPPLY, "local cap exceeded");
    }

    /// @notice Supply is fully explained by issuance and burns; no value is created or destroyed
    ///         anywhere else, including on the fee paths.
    function invariantSupplyIsExplainedByIssuanceAndBurns() public view {
        FortisNetToken token = _handler.token();
        assertEq(
            token.totalSupply(),
            _handler.INITIAL_SUPPLY() + _handler.ghostBridgeGrossMinted() - _handler.ghostBurned(),
            "totalSupply diverged from tracked issuance and burns"
        );
    }

    /// @notice Every bridge mint splits its gross amount exactly between recipient and treasury.
    function invariantBridgeMintsConserveTheGrossAmount() public view {
        assertEq(
            _handler.ghostBridgeRecipientPlusFee(),
            _handler.ghostBridgeGrossMinted(),
            "bridge mint recipient + fee diverged from gross"
        );
    }

    /// @notice Fee configuration stays within its bounds and always has a usable treasury.
    function invariantFeeConfigurationStaysValid() public view {
        FortisNetToken token = _handler.token();
        uint256 transferFee = token.getTransferFee();
        uint256 bridgeFee = token.getBridgeFee();
        assertEq(token.MAX_FEE_BPS(), SPEC_MAX_FEE_BPS, "the hardcoded fee ceiling itself changed");
        assertLe(transferFee, SPEC_MAX_FEE_BPS, "transfer fee above the hard ceiling");
        assertLe(bridgeFee, SPEC_MAX_FEE_BPS, "bridge fee above the hard ceiling");

        if (transferFee != 0 || bridgeFee != 0) {
            address treasury = token.getTreasury();
            assertTrue(treasury != address(0), "non-zero fee without a treasury");
        }
    }

    /// @notice A mint past the local cap never succeeds. Paired with `attemptOverCapBridgeMint`.
    function invariantLocalCapIsEnforced() public view {
        assertFalse(_handler.capBreached(), "a mint exceeded the local cap");
    }

    /// @notice The per-transaction bridge limit and both replay keys always hold. Paired with
    ///         `attemptOverLimitBridgeMint` and `attemptBridgeReplay`.
    function invariantBridgeMintGuardsHold() public view {
        assertFalse(_handler.bridgeGuardBreached(), "a bridge mint bypassed its limit or replay guard");
    }

    /// @notice The single-bridge-minter invariant: the minter always holds the fee exemption its
    ///         office carries.
    function invariantBridgeMinterStaysConsistent() public view {
        FortisNetToken token = _handler.token();
        address minter = token.getBridgeMinter();
        assertEq(minter, _handler.bridge(), "bridge minter changed unexpectedly");
        assertTrue(token.hasRole(token.BRIDGE_MINTER_ROLE(), minter), "configured minter lost its role");
        assertTrue(token.hasRole(token.FEE_EXEMPT_ROLE(), minter), "configured minter lost its fee exemption");
    }

    /// @dev Deterministic smoke test for the handler itself. The invariants above are only as good
    ///      as the handler that drives them: a guard that accidentally short-circuits an entry point
    ///      would leave every invariant holding vacuously. This pins each entry point down without
    ///      the flakiness of asserting per-sequence liveness, which would fail on an unlucky
    ///      sequence (for example one that exhausts the cap early) rather than on a real defect.
    function testHandlerEntryPointsAllDoWork() public {
        _handler.setTreasury(false);
        _handler.setTransferFee(100);
        _handler.setBridgeFee(100);
        assertGt(_handler.callsFeeChange(), 0, "fee configuration never executed");

        _handler.transfer(0, 1, 100e6);
        assertGt(_handler.callsTransfer(), 0, "transfer never executed");

        _handler.transferFrom(0, 2, 3, 100e6);
        assertGt(_handler.callsTransferFrom(), 0, "transferFrom never executed");

        _handler.burn(0, 10e6);
        _handler.burnFrom(0, 1, 10e6);
        assertGt(_handler.callsBurn(), 1, "burn/burnFrom never executed");

        _handler.bridgeMint(1, 100e6);
        assertGt(_handler.callsBridgeMint(), 0, "bridgeMint never executed");

        // Give the bridge a balance to burn from: it is `holders[6]` in the handler's set.
        assertEq(_handler.holders(6), _handler.bridge(), "holder index for the bridge moved");
        _handler.bridgeMint(6, 100e6);
        _handler.bridgeBurn(50e6);
        assertGt(_handler.callsBridgeBurn(), 0, "bridgeBurn never executed");

        _handler.setMaxBridgeMintAmount(500e6);

        // Park tokens on the token contract so recovery has something to move.
        FortisNetToken token = _handler.token();
        vm.prank(_handler.holders(0));
        token.transfer(address(token), 10e6);
        _handler.recoverFnt(0, token.balanceOf(address(token)));
        assertEq(_handler.token().balanceOf(address(_handler.token())), 0, "recoverFnt never executed");

        // The forbidden-operation probes must actually reach the token and be rejected by it.
        _handler.attemptOverLimitBridgeMint(0);
        _handler.attemptBridgeReplay(0, true);
        _handler.attemptBridgeReplay(0, false);
        // Lift the per-transaction limit so the over-cap probe is rejected by the cap, not the limit.
        _handler.setMaxBridgeMintAmount(token.MAX_SUPPLY());
        _handler.attemptOverCapBridgeMint(0);
        assertEq(_handler.callsBlockedAttempt(), 4, "blocked-operation probes never reached the token");
        assertFalse(_handler.capBreached());
        assertFalse(_handler.bridgeGuardBreached());

        // Clearing the treasury requires both fees to be stood down first.
        _handler.setTransferFee(0);
        _handler.setBridgeFee(0);
        _handler.setTreasury(true);
        assertEq(_handler.token().getTreasury(), address(0), "setTreasury(clear) never executed");
    }
}
