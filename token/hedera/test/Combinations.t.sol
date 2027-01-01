// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Test} from "forge-std/Test.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {IAccessControlDefaultAdminRules} from
    "@openzeppelin/contracts/access/extensions/IAccessControlDefaultAdminRules.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ChainTypes} from "xfn-evm/ChainTypes.sol";
import {FortisNetTokenController as Controller} from "../src/FortisNetTokenController.sol";
import {InterledgerBridgeHedera as Bridge} from "../src/InterledgerBridgeHedera.sol";
import {BridgeHarness} from "./helpers/BridgeHarness.sol";
import {ControllerFixture} from "./FortisNetTokenController.t.sol";
import {PairFixture} from "./InterledgerBridgeHedera.t.sol";

// These tests do not follow one story each. Each one lists the cases of a kind (callers, states, moments,
// faults), tries every combination of them from the same starting point, and compares what happens with a
// rule written down once. A combination nobody thought of is then still tried.

bytes4 constant OK = bytes4(0);

/// @dev Calls and returns the error's selector, or `OK`. A prank set just before applies to the call.
function attempt(address target, bytes memory data) returns (bytes4) {
    (bool ok, bytes memory reason) = target.call(data);
    if (ok) return OK;
    return reason.length < 4 ? bytes4(0xffffffff) : bytes4(reason);
}

contract FortisNetTokenControllerCombinationsTest is ControllerFixture {
    uint64 internal constant NEW_CHAIN = 7;
    address internal pauser = makeAddr("pauser");
    address internal recoverer = makeAddr("recoverer");
    BridgeHarness internal other;

    function setUp() public override {
        super.setUp();
        controller.mintGenesis();
        _openBridge();
        other = new BridgeHarness(controller);
        vm.startPrank(admin);
        controller.grantRole(pauseRole, pauser);
        controller.grantRole(recoveryRole, recoverer);
        // The administrator keeps only the administration, so each role is held by one account.
        controller.renounceRole(pauseRole, admin);
        controller.renounceRole(recoveryRole, admin);
        controller.setTreasury(fees);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- every caller on every gated function

    struct Gated {
        bytes data;
        bytes32 role;
        // The administrator may do it as well as the holder of `role`.
        bool orAdmin;
    }

    function _gated() internal view returns (Gated[] memory g) {
        g = new Gated[](24);
        uint256 limit = controller.getMaxBridgeMintAmount();
        bytes32 adminRole = bytes32(0);
        g[0] = Gated(abi.encodeCall(controller.proposeBridgeMinter, (address(other))), adminRole, false);
        g[1] = Gated(abi.encodeCall(controller.clearBridgeMinter, ()), adminRole, false);
        g[2] = Gated(abi.encodeCall(controller.setMaxBridgeMintAmount, (1)), adminRole, false);
        g[3] = Gated(abi.encodeCall(controller.proposeMaxBridgeMintAmount, (limit + 1)), adminRole, false);
        g[4] = Gated(abi.encodeCall(controller.proposeChain, (NEW_CHAIN + 1, ChainTypes.EVM)), adminRole, false);
        g[5] = Gated(abi.encodeCall(controller.unpauseBridge, ()), adminRole, false);
        g[6] = Gated(abi.encodeCall(controller.setTreasury, (fees)), adminRole, false);
        g[7] = Gated(abi.encodeCall(controller.proposeBridgeFee, (1)), adminRole, false);
        g[8] = Gated(abi.encodeCall(controller.setBridgeFee, (0)), adminRole, false);
        g[9] = Gated(abi.encodeCall(controller.grantRole, (pauseRole, bob)), adminRole, false);
        g[10] = Gated(abi.encodeCall(controller.revokeRole, (pauseRole, pauser)), adminRole, false);
        g[11] = Gated(abi.encodeCall(controller.beginDefaultAdminTransfer, (bob)), adminRole, false);
        g[12] = Gated(abi.encodeCall(controller.cancelDefaultAdminTransfer, ()), adminRole, false);
        g[13] = Gated(abi.encodeCall(controller.changeDefaultAdminDelay, (3 days)), adminRole, false);
        g[14] = Gated(abi.encodeCall(controller.rollbackDefaultAdminDelay, ()), adminRole, false);
        g[15] = Gated(abi.encodeCall(controller.pauseBridge, ()), pauseRole, false);
        g[16] = Gated(abi.encodeCall(controller.cancelBridgeMinterProposal, ()), pauseRole, true);
        g[17] = Gated(abi.encodeCall(controller.cancelMaxBridgeMintAmountProposal, ()), pauseRole, true);
        g[18] = Gated(abi.encodeCall(controller.cancelChainProposal, (NEW_CHAIN)), pauseRole, true);
        g[19] = Gated(abi.encodeCall(controller.cancelBridgeFeeProposal, ()), pauseRole, true);
        g[20] = Gated(abi.encodeCall(controller.recoverERC20, (IERC20(address(token)), bob, 1)), recoveryRole, false);
        g[21] = Gated(abi.encodeCall(controller.recoverHbar, (payable(bob))), recoveryRole, false);
        g[22] = Gated(
            abi.encodeCall(controller.mintForBridge, (bytes32(uint256(1)), CHAIN, bytes32(uint256(2)), 0, bob, UNIT, 0)),
            minterRole,
            false
        );
        g[23] = Gated(abi.encodeCall(controller.burnForBridge, (bytes32(uint256(1)), CHAIN, UNIT)), minterRole, false);
    }

    /// @dev 24 gated functions by 6 callers. Whoever lacks the role is refused for that reason and nothing
    ///      else; whoever holds it is never refused for that reason.
    function testEveryGatedFunctionAgainstEveryCaller() public {
        // Something for the cancellers, the recovery and the burn to act on.
        vm.startPrank(admin);
        controller.proposeBridgeMinter(address(other));
        controller.proposeMaxBridgeMintAmount(controller.getMaxBridgeMintAmount() + 1);
        controller.proposeChain(NEW_CHAIN, ChainTypes.EVM);
        controller.proposeBridgeFee(1);
        token.transfer(address(bridge), UNIT);
        token.transfer(address(controller), UNIT);
        vm.stopPrank();
        bridge.approve(UNIT);
        vm.deal(address(controller), 1);

        Gated[] memory gated = _gated();
        address[6] memory callers = [alice, admin, pauser, recoverer, address(bridge), address(other)];
        uint256 allowedCalls;
        uint256 start = vm.snapshotState();
        for (uint256 i; i < gated.length; ++i) {
            for (uint256 j; j < callers.length; ++j) {
                address caller = callers[j];
                bool allowed = controller.hasRole(gated[i].role, caller)
                    || (gated[i].orAdmin && controller.hasRole(bytes32(0), caller));
                vm.prank(caller);
                (bool ok, bytes memory reason) = address(controller).call(gated[i].data);
                if (allowed) {
                    ++allowedCalls;
                    assertTrue(ok, string.concat("function ", vm.toString(i), " refused its role holder"));
                } else {
                    assertFalse(ok);
                    assertEq(reason, _missingRole(caller, gated[i].role), vm.toString(i));
                }
                vm.revertToState(start);
            }
        }
        // 15 for the administrator, 1 + 4 for the pauser, 4 more for the administrator as canceller, 2 for
        // the recovery role and 2 for the bridge.
        assertEq(allowedCalls, 28);
    }

    // ---------------------------------------------------------------- every proposal in every state

    uint256 internal constant KINDS = 4;

    function _proposal(uint256 kind) internal view returns (bytes memory) {
        if (kind == 0) return abi.encodeCall(controller.proposeBridgeMinter, (address(other)));
        if (kind == 1) return abi.encodeCall(controller.proposeMaxBridgeMintAmount, (_raisedLimit()));
        if (kind == 2) return abi.encodeCall(controller.proposeChain, (NEW_CHAIN, ChainTypes.RAW32));
        return abi.encodeCall(controller.proposeBridgeFee, (150));
    }

    function _activation(uint256 kind) internal view returns (bytes memory) {
        if (kind == 0) return abi.encodeCall(controller.activateBridgeMinter, ());
        if (kind == 1) return abi.encodeCall(controller.activateMaxBridgeMintAmount, ());
        if (kind == 2) return abi.encodeCall(controller.activateChain, (NEW_CHAIN));
        return abi.encodeCall(controller.activateBridgeFee, ());
    }

    function _cancellation(uint256 kind) internal view returns (bytes memory) {
        if (kind == 0) return abi.encodeCall(controller.cancelBridgeMinterProposal, ());
        if (kind == 1) return abi.encodeCall(controller.cancelMaxBridgeMintAmountProposal, ());
        if (kind == 2) return abi.encodeCall(controller.cancelChainProposal, (NEW_CHAIN));
        return abi.encodeCall(controller.cancelBridgeFeeProposal, ());
    }

    function _nothingPending(uint256 kind) internal pure returns (bytes4) {
        if (kind == 0) return Controller.NoPendingBridgeMinter.selector;
        if (kind == 1) return Controller.NoPendingMaxBridgeMintAmount.selector;
        if (kind == 2) return Controller.NoPendingChain.selector;
        return Controller.NoPendingBridgeFee.selector;
    }

    function _raisedLimit() internal view returns (uint256) {
        return controller.DEFAULT_MAX_BRIDGE_MINT_AMOUNT() + UNIT;
    }

    function _applied(uint256 kind) internal view returns (bool) {
        if (kind == 0) return controller.getBridgeMinter() == address(other);
        if (kind == 1) return controller.getMaxBridgeMintAmount() == _raisedLimit();
        if (kind == 2) return controller.getChainType(NEW_CHAIN) == ChainTypes.RAW32;
        return controller.getBridgeFee() == 150;
    }

    // What a proposal has been through.
    uint256 internal constant NEVER_MADE = 0;
    uint256 internal constant WAITING = 1;
    uint256 internal constant READY = 2;
    uint256 internal constant LAST_MOMENT = 3;
    uint256 internal constant EXPIRED = 4;
    uint256 internal constant CANCELLED = 5;
    uint256 internal constant ACTIVATED = 6;
    uint256 internal constant ADMINISTRATOR_CHANGED = 7;
    uint256 internal constant ADMINISTRATOR_RENOUNCED = 8;
    uint256 internal constant STATES = 9;

    function _bring(uint256 kind, uint256 state) internal {
        if (state == NEVER_MADE) return;
        uint256 start = vm.getBlockTimestamp();
        // Built first: reading the limit is a call, and would use up the prank.
        bytes memory proposal = _proposal(kind);
        vm.prank(admin);
        assertEq(attempt(address(controller), proposal), OK);
        if (state == WAITING) vm.warp(start + 2 days - 1);
        if (state == READY) vm.warp(start + 2 days);
        if (state == LAST_MOMENT) vm.warp(start + 9 days);
        if (state == EXPIRED) vm.warp(start + 9 days + 1);
        if (state == CANCELLED) {
            vm.prank(pauser);
            assertEq(attempt(address(controller), _cancellation(kind)), OK);
        }
        if (state == ACTIVATED) {
            vm.warp(start + 2 days);
            assertEq(attempt(address(controller), _activation(kind)), OK);
        }
        if (state == ADMINISTRATOR_CHANGED || state == ADMINISTRATOR_RENOUNCED) {
            address next = state == ADMINISTRATOR_CHANGED ? bob : address(0);
            vm.prank(admin);
            controller.beginDefaultAdminTransfer(next);
            vm.warp(start + 2 days + 1);
            if (next == bob) {
                vm.prank(bob);
                controller.acceptDefaultAdminTransfer();
            } else {
                vm.prank(admin);
                controller.renounceRole(bytes32(0), admin);
            }
        }
    }

    /// @dev Four kinds of proposal in nine states, each then activated by a stranger and cancelled by the
    ///      pauser. It takes effect in exactly one window, and a change of administrator voids it.
    function testEveryProposalInEveryState() public {
        uint256 start = vm.snapshotState();
        for (uint256 kind; kind < KINDS; ++kind) {
            for (uint256 state; state < STATES; ++state) {
                _bring(kind, state);
                bool applied = _applied(kind);
                assertEq(applied, state == ACTIVATED);
                bool open = state == WAITING || state == READY || state == LAST_MOMENT;

                uint256 here = vm.snapshotState();
                vm.prank(alice);
                bytes4 result = attempt(address(controller), _activation(kind));
                if (state == READY || state == LAST_MOMENT) {
                    assertEq(result, OK, "activates in its window");
                    assertTrue(_applied(kind));
                } else {
                    assertEq(
                        result,
                        state == WAITING
                            ? Controller.ProposalNotReady.selector
                            : state == EXPIRED ? Controller.ProposalExpired.selector : _nothingPending(kind),
                        string.concat("activation of kind ", vm.toString(kind), " in state ", vm.toString(state))
                    );
                    assertEq(_applied(kind), applied);
                }
                vm.revertToState(here);

                vm.prank(pauser);
                result = attempt(address(controller), _cancellation(kind));
                assertEq(
                    result,
                    open ? OK : _nothingPending(kind),
                    string.concat("cancellation of kind ", vm.toString(kind), " in state ", vm.toString(state))
                );
                // Once cancelled, it can no longer be activated at any later moment.
                if (open) {
                    vm.warp(vm.getBlockTimestamp() + 2 days);
                    assertEq(attempt(address(controller), _activation(kind)), _nothingPending(kind));
                }
                assertEq(_applied(kind), applied);
                vm.revertToState(start);
            }
        }
    }

    // ---------------------------------------------------------------- every condition of a bridge mint

    function _mintUnder(uint256 mask) internal returns (bool expected, bool ok, uint128 gross, address recipient) {
        bool withFee = mask & 16 != 0;
        if (withFee) _setBridgeFee(100);
        if (mask & 32 != 0) {
            vm.prank(fees);
            token.dissociate();
        }
        if (mask & 1 != 0) {
            vm.prank(pauser);
            controller.pauseBridge();
        }
        if (mask & 2 != 0) {
            vm.prank(admin);
            controller.clearBridgeMinter();
        }
        gross = mask & 4 != 0 ? uint128(controller.getMaxBridgeMintAmount() + 1) : 100 * UNIT;
        uint64 chain = mask & 8 != 0 ? 99 : CHAIN;
        recipient = mask & 64 != 0 ? makeAddr("not associated") : bob;
        expected = mask & (1 | 2 | 4 | 8 | 64) == 0 && !(withFee && mask & 32 != 0);
        (ok,) = address(bridge).call(
            abi.encodeCall(bridge.mint, (bytes32(uint256(1)), chain, bytes32(uint256(2)), recipient, gross, 0))
        );
    }

    /// @dev Seven things can each stop a bridge mint: the pause, a removed bridge, an amount over the limit,
    ///      an unregistered chain, a recipient or a fee treasury that cannot receive XFN, the latter only
    ///      while a fee is set. All 128 combinations: the mint happens when none applies, and otherwise
    ///      nothing at all is minted.
    function testABridgeMintHappensOnlyWhenNothingStandsInItsWay() public {
        uint256 start = vm.snapshotState();
        uint256 successes;
        for (uint256 mask; mask < 128; ++mask) {
            (bool expected, bool ok, uint128 gross, address recipient) = _mintUnder(mask);
            assertEq(ok, expected, string.concat("combination ", vm.toString(mask)));
            if (ok) {
                ++successes;
                uint256 fee = mask & 16 != 0 ? gross / 100 : 0;
                assertEq(token.totalSupply(), GENESIS + gross);
                assertEq(token.balanceOf(recipient), gross - fee);
                assertEq(token.balanceOf(fees), fee);
            } else {
                assertEq(token.totalSupply(), GENESIS);
                assertEq(token.balanceOf(recipient), 0);
                assertEq(token.balanceOf(fees), 0);
            }
            assertEq(token.balanceOf(address(controller)), 0);
            vm.revertToState(start);
        }
        // No fee: the treasury's state does not matter (2). With a fee: it must be able to receive (1).
        assertEq(successes, 3);
    }
}

contract InterledgerBridgeHederaCombinationsTest is PairFixture {
    uint256 internal constant EARLY = 0;
    uint256 internal constant FROM_REFUND_TIME = 1;
    uint256 internal constant FROM_BURN_DEADLINE = 2;

    function setUp() public override {
        super.setUp();
        vm.chainId(HEDERA);
    }

    function _clone(Bridge.Transfer memory t) internal pure returns (Bridge.Transfer memory) {
        return abi.decode(abi.encode(t), (Bridge.Transfer));
    }

    function _moment(Bridge.Transfer memory t, uint256 start, uint256 moment) internal {
        vm.warp(moment == EARLY ? start : moment == FROM_REFUND_TIME ? t.refundAfter : t.burnBefore);
    }

    // ---------------------------------------------------------------- a deposit in every state

    uint256 internal constant NOT_LOCKED = 0;
    uint256 internal constant LOCKED = 1;
    uint256 internal constant PROCESSING = 2;
    uint256 internal constant BURNED = 3;
    uint256 internal constant REFUNDED = 4;
    uint256 internal constant PROCESSING_CANCELLED = 5;

    /// @dev A transfer leaving Hedera, brought to `state` and back to the moment it was locked.
    function _deposit(uint256 state) internal returns (Bridge.Transfer memory t) {
        uint256 start = vm.getBlockTimestamp();
        t = _lock(hedera, bob, 100 * UNIT);
        if (state == NOT_LOCKED) t.nonce += 100;
        if (state == PROCESSING || state == BURNED || state == PROCESSING_CANCELLED) {
            _register(ethereum, t);
            _process(hedera, t);
        }
        if (state == BURNED) _burn(hedera, t);
        if (state == REFUNDED) {
            vm.warp(t.refundAfter);
            hedera.refundDeposit(hedera.computeTransferId(t));
        }
        if (state == PROCESSING_CANCELLED) {
            vm.warp(t.burnBefore);
            hedera.cancelProcessing(hedera.computeTransferId(t));
        }
        vm.warp(start);
        vm.chainId(HEDERA);
    }

    function _depositAction(uint256 action, Bridge.Transfer memory t) internal returns (bytes memory) {
        bytes32 id = hedera.computeTransferId(t);
        if (action == 0) {
            Bridge.Receipt memory r = _receipt(t, "registry");
            Bridge.Certificate memory c = _cert(hedera, hedera.REGISTRY_FINALIZED(), t, keccak256(abi.encode(r)));
            return abi.encodeCall(hedera.markProcessing, (id, r, c));
        }
        if (action == 1) {
            (, bytes32 receiptHash) = hedera.deposits(id);
            Bridge.Certificate memory c = _cert(hedera, hedera.AUTHORIZE_BURN(), t, receiptHash);
            return abi.encodeCall(hedera.burnTransfer, (id, SECRET, c));
        }
        if (action == 2) return abi.encodeCall(hedera.refundDeposit, (id));
        return abi.encodeCall(hedera.cancelProcessing, (id));
    }

    /// @dev The rule: each step needs one state and one span of time.
    function _depositRule(uint256 state, uint256 action, uint256 moment) internal pure returns (bytes4) {
        uint256 needed = action == 0 || action == 2 ? LOCKED : PROCESSING;
        if (state != needed) return Bridge.InvalidState.selector;
        bool inTime;
        if (action == 0) inTime = moment == EARLY; // processing starts before the refund time
        if (action == 1) inTime = moment != FROM_BURN_DEADLINE; // the burn comes before its deadline
        if (action == 2) inTime = moment != EARLY; // the refund from the refund time on
        if (action == 3) inTime = moment == FROM_BURN_DEADLINE; // and from the burn deadline once processing
        return inTime ? OK : Bridge.InvalidDeadline.selector;
    }

    /// @dev Six states by four steps by three moments. Also: XFN leaves the bridge in exactly three of the
    ///      72 combinations, and never twice.
    function testEveryStepOnADepositInEveryStateAtEveryMoment() public {
        uint256 start = vm.snapshotState();
        uint256 began = vm.getBlockTimestamp();
        uint256 worked;
        for (uint256 state; state <= PROCESSING_CANCELLED; ++state) {
            Bridge.Transfer memory t = _deposit(state);
            uint256 held = token.balanceOf(address(hedera));
            uint256 here = vm.snapshotState();
            for (uint256 action; action < 4; ++action) {
                for (uint256 moment; moment < 3; ++moment) {
                    _moment(t, began, moment);
                    bytes4 result = attempt(address(hedera), _depositAction(action, t));
                    assertEq(
                        result,
                        _depositRule(state, action, moment),
                        string.concat(
                            "state ", vm.toString(state), " step ", vm.toString(action), " moment ", vm.toString(moment)
                        )
                    );
                    if (result == OK) ++worked;
                    // Only a burn or a refund moves XFN, and then all of this deposit.
                    assertEq(token.balanceOf(address(hedera)), result == OK && action != 0 ? held - 100 * UNIT : held);
                    assertEq(token.balanceOf(address(hedera)), hedera.totalLocked());
                    vm.revertToState(here);
                }
            }
            vm.revertToState(start);
        }
        // Processing once; the burn at two moments; each refund at one or two.
        assertEq(worked, 1 + 2 + 2 + 1);
    }

    // ---------------------------------------------------------------- a registry in every state

    uint256 internal constant NOT_REGISTERED = 0;
    uint256 internal constant AWAITING_BURN = 1;
    uint256 internal constant MINTED = 2;
    uint256 internal constant REGISTRY_CANCELLED = 3;

    /// @dev A transfer arriving on Hedera, its registry brought to `state`, back at the moment of the lock.
    function _registry(uint256 state) internal returns (Bridge.Transfer memory t) {
        uint256 start = vm.getBlockTimestamp();
        t = _lock(ethereum, bob, 100 * UNIT);
        if (state != NOT_REGISTERED) _register(hedera, t);
        if (state == MINTED) _mintFromBurn(hedera, t);
        if (state == REGISTRY_CANCELLED) {
            vm.warp(t.burnBefore);
            Bridge.Receipt memory r = _receipt(t, "refund");
            hedera.cancelRegistration(t, r, _cert(hedera, hedera.REFUND_FINALIZED(), t, keccak256(abi.encode(r))));
        }
        vm.warp(start);
        vm.chainId(HEDERA);
    }

    function _registryAction(uint256 action, Bridge.Transfer memory t) internal returns (bytes memory) {
        if (action == 0) {
            Bridge.Receipt memory r = _receipt(t, "lock");
            Bridge.Certificate memory c = _cert(hedera, hedera.LOCK_FINALIZED(), t, keccak256(abi.encode(r)));
            return abi.encodeCall(hedera.registerTransfer, (t, r, c));
        }
        if (action == 1) {
            // Another burn than the one a minted registry was minted for.
            Bridge.BurnEvidence memory e = Bridge.BurnEvidence(_receipt(t, "second burn"), 1);
            Bridge.Certificate memory c = _cert(hedera, hedera.BURN_FINALIZED(), t, keccak256(abi.encode(e)));
            return abi.encodeCall(hedera.mintFromBurn, (t, e, c));
        }
        Bridge.Receipt memory refund = _receipt(t, "refund");
        Bridge.Certificate memory cert = _cert(hedera, hedera.REFUND_FINALIZED(), t, keccak256(abi.encode(refund)));
        return abi.encodeCall(hedera.cancelRegistration, (t, refund, cert));
    }

    function _registryRule(uint256 state, uint256 action, uint256 moment) internal pure returns (bytes4) {
        if (action == 0) {
            // Registration looks at the clock first.
            if (moment != EARLY) return Bridge.InvalidDeadline.selector;
            return state == NOT_REGISTERED ? OK : Bridge.InvalidState.selector;
        }
        if (state != AWAITING_BURN) return Bridge.InvalidState.selector;
        // A burn can be minted whenever it is attested; a registry closes only once no burn can follow.
        if (action == 1) return OK;
        return moment == FROM_BURN_DEADLINE ? OK : Bridge.InvalidDeadline.selector;
    }

    /// @dev Four states by three steps by three moments. XFN is minted only from a registry that awaits its
    ///      burn, so never twice and never after the registry was closed.
    function testEveryStepOnARegistryInEveryStateAtEveryMoment() public {
        uint256 start = vm.snapshotState();
        uint256 began = vm.getBlockTimestamp();
        for (uint256 state; state <= REGISTRY_CANCELLED; ++state) {
            Bridge.Transfer memory t = _registry(state);
            uint256 supply = token.totalSupply();
            assertEq(supply, state == MINTED ? GENESIS + 100 * UNIT : GENESIS);
            uint256 here = vm.snapshotState();
            for (uint256 action; action < 3; ++action) {
                for (uint256 moment; moment < 3; ++moment) {
                    _moment(t, began, moment);
                    bytes4 result = attempt(address(hedera), _registryAction(action, t));
                    assertEq(
                        result,
                        _registryRule(state, action, moment),
                        string.concat(
                            "state ", vm.toString(state), " step ", vm.toString(action), " moment ", vm.toString(moment)
                        )
                    );
                    assertEq(token.totalSupply(), result == OK && action == 1 ? supply + 100 * UNIT : supply);
                    vm.revertToState(here);
                }
            }
            vm.revertToState(start);
        }
    }

    // ---------------------------------------------------------------- every field of an arriving transfer

    uint256 internal constant FIELD_FAULTS = 18;

    function _spoiled(Bridge.Transfer memory good, uint256 fault) internal view returns (Bridge.Transfer memory t) {
        t = _clone(good);
        if (fault == 0) t.sourceChainId = 10;
        if (fault == 1) t.sourceBridge = _party(address(0xB1));
        if (fault == 2) t.sourceToken = _party(address(0xB2));
        if (fault == 3) t.destinationChainId = 296;
        if (fault == 4) t.destinationBridge = _party(address(0xB3));
        if (fault == 5) t.destinationToken = _party(address(controller));
        if (fault == 6) t.recipient = keccak256("not an address");
        if (fault == 7) t.recipient = bytes32(0);
        if (fault == 8) t.recipient = _party(address(hedera));
        if (fault == 9) t.recipient = _party(address(token));
        if (fault == 10) t.recipient = _party(address(controller));
        if (fault == 11) t.depositor = bytes32(0);
        if (fault == 12) t.depositor = keccak256("not an address");
        if (fault == 13) t.amount = 0;
        if (fault == 14) t.minimumRecipientAmount = t.amount + 1;
        if (fault == 15) t.hashlock = bytes32(0);
        if (fault == 16) t.refundAfter = 0;
        if (fault == 17) t.burnBefore = t.refundAfter;
    }

    /// @dev Eighteen ways a transfer can be wrong, by the three steps that take one. Signed by every
    ///      validator all the same: the validators cannot make the bridge accept it.
    function testEveryFaultInAnArrivingTransferIsRefusedAtEveryStep() public {
        Bridge.Transfer memory good = _lock(ethereum, bob, 100 * UNIT);
        _register(hedera, good);
        vm.warp(good.burnBefore);
        for (uint256 fault; fault < FIELD_FAULTS; ++fault) {
            Bridge.Transfer memory t = _spoiled(good, fault);
            for (uint256 action; action < 3; ++action) {
                assertEq(
                    attempt(address(hedera), _registryAction(action, t)),
                    Bridge.InvalidTransfer.selector,
                    string.concat("fault ", vm.toString(fault), " step ", vm.toString(action))
                );
            }
        }
        assertEq(token.totalSupply(), GENESIS);
        // The transfer as it was locked is still good.
        assertEq(attempt(address(hedera), _registryAction(1, good)), OK);
        assertEq(token.balanceOf(bob), 100 * UNIT);
    }

    // ---------------------------------------------------------------- every certificate fault at every step

    uint256 internal constant STEPS = 6;
    uint256 internal constant CERTIFICATE_FAULTS = 11;

    Bridge.Transfer internal _transfer;
    Bridge.Receipt internal _evidenceReceipt;
    Bridge.SupplyCheckpoint internal _checkpoint;
    bytes32 internal _stage;
    bytes32 internal _id;
    bytes32 internal _evidence;
    bool internal _needsA;
    bool internal _needsB;

    /// @dev Brings a transfer to just before `step` and records what its certificate has to sign.
    function _prepare(uint256 step) internal {
        Bridge.Transfer memory t = _lock(step == 1 || step == 2 ? hedera : ethereum, bob, 100 * UNIT);
        (_needsA, _needsB) = (step != 2, step > 1);
        if (step == 0) (_stage, _evidenceReceipt) = (hedera.LOCK_FINALIZED(), _receipt(t, "lock"));
        if (step == 1) {
            _register(ethereum, t);
            (_stage, _evidenceReceipt) = (hedera.REGISTRY_FINALIZED(), _receipt(t, "registry"));
        }
        if (step == 2) {
            _register(ethereum, t);
            _process(hedera, t);
            _stage = hedera.AUTHORIZE_BURN();
        }
        if (step == 3) {
            _register(hedera, t);
            (_stage, _evidenceReceipt) = (hedera.BURN_FINALIZED(), _receipt(t, "burn"));
        }
        if (step == 4) {
            _register(hedera, t);
            vm.warp(t.burnBefore);
            (_stage, _evidenceReceipt) = (hedera.REFUND_FINALIZED(), _receipt(t, "refund"));
        }
        if (step == 5) {
            _stage = hedera.SUPPLY_FINALIZED();
            _checkpoint = Bridge.SupplyCheckpoint(10, keccak256("block 10"), 5 * UNIT);
        }
        vm.chainId(HEDERA);
        _transfer = t;
        _id = step == 5 ? bytes32(0) : hedera.computeTransferId(t);
        if (step == 2) (, _evidence) = hedera.deposits(_id);
        else if (step == 3) _evidence = keccak256(abi.encode(Bridge.BurnEvidence(_evidenceReceipt, 1)));
        else if (step == 5) _evidence = keccak256(abi.encode(_checkpoint));
        else _evidence = keccak256(abi.encode(_evidenceReceipt));
    }

    function _stepCall(uint256 step, Bridge.Certificate memory c) internal view returns (bytes memory) {
        Bridge.Transfer memory t = _transfer;
        Bridge.Receipt memory r = _evidenceReceipt;
        if (step == 0) return abi.encodeCall(hedera.registerTransfer, (t, r, c));
        if (step == 1) return abi.encodeCall(hedera.markProcessing, (_id, r, c));
        if (step == 2) return abi.encodeCall(hedera.burnTransfer, (_id, SECRET, c));
        if (step == 3) return abi.encodeCall(hedera.mintFromBurn, (t, Bridge.BurnEvidence(r, 1), c));
        if (step == 4) return abi.encodeCall(hedera.cancelRegistration, (t, r, c));
        return abi.encodeCall(hedera.reportRemoteSupply, (_checkpoint, c));
    }

    function _signed(bytes32 stage, bytes32 id, bytes32 evidence, uint256 epoch, uint64 validUntil, Bridge signedFor)
        internal
        view
        returns (Bridge.Certificate memory c)
    {
        (c.epoch, c.validUntil) = (epoch, validUntil);
        bytes32 digest = signedFor.attestationDigest(stage, id, evidence, epoch, validUntil);
        c.signaturesA = _sign(digest, 11, 12);
        c.signaturesB = _sign(digest, 21, 22);
    }

    /// @dev A certificate for the prepared step with one thing wrong, and the error it must meet.
    function _faulty(uint256 fault) internal view returns (Bridge.Certificate memory c, bytes4 expected) {
        uint256 epoch = hedera.validatorEpoch();
        uint64 validUntil = uint64(vm.getBlockTimestamp() + 1 days);
        c = _signed(_stage, _id, _evidence, epoch, validUntil, hedera);
        expected = Bridge.InvalidSignature.selector;
        if (fault == 0) {
            // Signed for another set of validators.
            c = _signed(_stage, _id, _evidence, epoch + 1, validUntil, hedera);
            expected = Bridge.InvalidCertificate.selector;
        }
        if (fault == 1) {
            // Expired, though signed as such.
            c = _signed(_stage, _id, _evidence, epoch, uint64(vm.getBlockTimestamp() - 1), hedera);
            expected = Bridge.InvalidCertificate.selector;
        }
        if (fault == 2) {
            // A group it needs has not signed.
            if (_needsA) c.signaturesA = new bytes[](0);
            else c.signaturesB = new bytes[](0);
            expected = Bridge.InvalidCertificate.selector;
        }
        if (fault == 3) {
            // One signature short of the quorum, in the last group it needs.
            bytes[] memory one = new bytes[](1);
            one[0] = _needsB ? c.signaturesB[0] : c.signaturesA[0];
            if (_needsB) c.signaturesB = one;
            else c.signaturesA = one;
            expected = Bridge.InvalidCertificate.selector;
        }
        // Its lifetime extended after signing.
        if (fault == 4) c.validUntil += 1;
        // Signed for another step, another transfer, other evidence, or the bridge on the other chain.
        if (fault == 5) {
            c = _signed(
                _stage == hedera.BURN_FINALIZED() ? hedera.LOCK_FINALIZED() : hedera.BURN_FINALIZED(),
                _id,
                _evidence,
                epoch,
                validUntil,
                hedera
            );
        }
        if (fault == 6) c = _signed(_stage, keccak256("another transfer"), _evidence, epoch, validUntil, hedera);
        if (fault == 7) c = _signed(_stage, _id, keccak256("other evidence"), epoch, validUntil, hedera);
        if (fault == 8) c = _signed(_stage, _id, _evidence, epoch, validUntil, ethereum);
        if (fault == 9) {
            // One validator signing twice.
            if (_needsB) c.signaturesB[1] = c.signaturesB[0];
            else c.signaturesA[1] = c.signaturesA[0];
        }
        if (fault == 10) {
            // Each group signing in the other's place.
            (c.signaturesA, c.signaturesB) = (c.signaturesB, c.signaturesA);
        }
    }

    /// @dev Six steps that take a certificate by eleven ways one can be wrong. The untouched certificate
    ///      is accepted at every step, so each refusal is down to the one fault.
    function testEveryCertificateFaultIsRefusedAtEveryStep() public {
        uint256 start = vm.snapshotState();
        for (uint256 step; step < STEPS; ++step) {
            _prepare(step);
            uint256 supply = token.totalSupply();
            uint256 locked = hedera.totalLocked();
            uint256 here = vm.snapshotState();
            for (uint256 fault; fault < CERTIFICATE_FAULTS; ++fault) {
                (Bridge.Certificate memory c, bytes4 expected) = _faulty(fault);
                assertEq(
                    attempt(address(hedera), _stepCall(step, c)),
                    expected,
                    string.concat("step ", vm.toString(step), " fault ", vm.toString(fault))
                );
                assertEq(token.totalSupply(), supply);
                assertEq(hedera.totalLocked(), locked);
                vm.revertToState(here);
            }
            Bridge.Certificate memory good = _signed(
                _stage, _id, _evidence, hedera.validatorEpoch(), uint64(vm.getBlockTimestamp() + 1 days), hedera
            );
            assertEq(attempt(address(hedera), _stepCall(step, good)), OK, vm.toString(step));
            vm.revertToState(start);
        }
    }

    // ---------------------------------------------------------------- every caller on the bridge

    /// @dev The bridge's administrator functions against a stranger, a guardian, the controller and the
    ///      other bridge. Only cancelling a validator change is also the guardian's.
    function testEveryBridgeAdministratorFunctionAgainstEveryCaller() public {
        bytes32 guardianRole = hedera.GUARDIAN_ROLE();
        address guardian = makeAddr("guardian");
        vm.startPrank(admin);
        hedera.grantRole(guardianRole, guardian);
        hedera.proposeValidators(_config());
        vm.stopPrank();
        vm.prank(alice);
        token.transfer(address(hedera), UNIT);
        vm.deal(address(hedera), 1);

        bytes[] memory calls = new bytes[](10);
        calls[0] = abi.encodeCall(hedera.setCounterpart, (_party(address(ethereum)), _party(address(ethToken))));
        calls[1] = abi.encodeCall(hedera.proposeValidators, (_config()));
        calls[2] = abi.encodeCall(hedera.recoverExcess, (bob));
        calls[3] = abi.encodeCall(hedera.recoverHbar, (payable(bob)));
        calls[4] = abi.encodeCall(hedera.grantRole, (guardianRole, bob));
        calls[5] = abi.encodeCall(hedera.revokeRole, (guardianRole, guardian));
        calls[6] = abi.encodeCall(hedera.beginDefaultAdminTransfer, (bob));
        calls[7] = abi.encodeCall(hedera.cancelDefaultAdminTransfer, ());
        calls[8] = abi.encodeCall(hedera.changeDefaultAdminDelay, (3 days));
        calls[9] = abi.encodeCall(hedera.rollbackDefaultAdminDelay, ());
        address[4] memory outsiders = [alice, guardian, address(controller), address(ethereum)];
        for (uint256 i; i < calls.length; ++i) {
            for (uint256 j; j < outsiders.length; ++j) {
                vm.prank(outsiders[j]);
                (bool ok, bytes memory reason) = address(hedera).call(calls[i]);
                assertFalse(ok);
                assertEq(
                    reason,
                    abi.encodeWithSelector(
                        IAccessControl.AccessControlUnauthorizedAccount.selector, outsiders[j], bytes32(0)
                    ),
                    vm.toString(i)
                );
            }
        }
        // The administrator passes the gate on each; pairing again is refused for its own reason.
        uint256 start = vm.snapshotState();
        for (uint256 i; i < calls.length; ++i) {
            vm.prank(admin);
            assertEq(attempt(address(hedera), calls[i]), i == 0 ? Bridge.InvalidConfiguration.selector : OK);
            vm.revertToState(start);
        }

        bytes memory cancel = abi.encodeCall(hedera.cancelValidatorProposal, ());
        address[3] memory refused = [alice, address(controller), address(ethereum)];
        for (uint256 j; j < refused.length; ++j) {
            vm.prank(refused[j]);
            assertEq(attempt(address(hedera), cancel), IAccessControl.AccessControlUnauthorizedAccount.selector);
        }
        vm.prank(guardian);
        assertEq(attempt(address(hedera), cancel), OK);
        vm.revertToState(start);
        vm.prank(admin);
        assertEq(attempt(address(hedera), cancel), OK);
    }
}

/// @dev Transfers in both directions between the Hedera bridge and the EVM bridge, each moved one step at
///      a time in whatever order the fuzzer picks, with time passing in between. A transfer whose deadline
///      has passed takes the refund path from wherever it stands.
///
///      Mixed in is the maintenance of the Hedera side: pausing, the mint limit, the bridge fee, removing
///      and appointing the bridge again, changing the validators, handing both administrations over, and
///      the fee treasury or a recipient leaving the token. Before each step the handler works out, from
///      what the contracts report, whether that step can go through, and the step must do exactly that.
contract PairHandler is PairFixture {
    struct Flight {
        Bridge.Transfer transfer;
        bool fromHedera;
        // 0 locked, 1 registered, 2 processing, 3 burned, 4 refunded with its registry still open, 5 done.
        uint8 stage;
    }

    Flight[] private _flights;
    address private _pauser = makeAddr("pauser");
    address private _secondAdmin = makeAddr("second administrator");
    uint256 public total;
    uint256 public completed;
    uint256 public refunded;
    uint256 public feesCollected;
    /// @notice Steps that maintenance held back, and steps it let through afterwards.
    uint256 public heldBack;

    constructor() {
        setUp();
        total = token.totalSupply() + ethToken.totalSupply();
        vm.startPrank(admin);
        controller.grantRole(pauseRole, _pauser);
        controller.setTreasury(fees);
        vm.stopPrank();
        vm.prank(_secondAdmin);
        token.associate();
        // A fee from the start, so that it is collected in every run; `bridgeFee` changes it from there.
        _setBridgeFee(100);
    }

    /// @dev Signs with whichever keys are the Hedera bridge's validators now: `changeValidators` swaps
    ///      the two groups.
    function _cert(Bridge bridge, bytes32 stage, Bridge.Transfer memory t, bytes32 evidence)
        internal
        override
        returns (Bridge.Certificate memory c)
    {
        vm.chainId(uint64(bridge.localChainId()));
        c.epoch = bridge.validatorEpoch();
        c.validUntil = uint64(vm.getBlockTimestamp() + 1 days);
        bytes32 digest = bridge.attestationDigest(stage, bridge.computeTransferId(t), evidence, c.epoch, c.validUntil);
        bool swapped = bridge.validatorGroup(vm.addr(11)) == 2;
        c.signaturesA = swapped ? _sign(digest, 21, 22) : _sign(digest, 11, 12);
        c.signaturesB = swapped ? _sign(digest, 11, 12) : _sign(digest, 21, 22);
    }

    // ---------------------------------------------------------------- transfers

    function lock(uint256 amount, bool fromHedera, bool toBob) external {
        Bridge source = fromHedera ? hedera : ethereum;
        uint256 held = source.token().balanceOf(alice);
        if (held == 0) return;
        Bridge.Transfer memory t = _lock(source, toBob ? bob : alice, bound(amount, 1, held));
        _flights.push(Flight(t, fromHedera, 0));
    }

    /// @dev One step of one transfer, for `step` to call through `this` so that a refusal is caught.
    function relay(uint256 index, uint8 stage) external {
        require(msg.sender == address(this), "handler only");
        Flight storage flight = _flights[index];
        Bridge.Transfer memory t = flight.transfer;
        (Bridge source, Bridge destination) = flight.fromHedera ? (hedera, ethereum) : (ethereum, hedera);
        if (stage == 0) _register(destination, t);
        else if (stage == 1) _process(source, t);
        else if (stage == 2) _burn(source, t);
        else _mintFromBurn(destination, t);
    }

    /// @dev What Hedera's maintenance does to a step. Ethereum's side is left alone.
    function _heldBack(Flight storage flight, uint8 stage) private view returns (bool) {
        Bridge.Transfer memory t = flight.transfer;
        address recipient = address(uint160(uint256(t.recipient)));
        bool appointed = controller.getBridgeMinter() == address(hedera);
        // Registration asks whether the transfer could be minted now, fee aside.
        if (stage == 0) {
            return !flight.fromHedera
                && (controller.mintableBy(address(hedera)) < t.amount || !token.associated(recipient));
        }
        // A bridge that was removed can no longer burn.
        if (stage == 2) return flight.fromHedera && !appointed;
        if (stage != 3 || flight.fromHedera) return false;
        uint256 fee = t.amount * controller.getBridgeFee() / 10_000;
        return controller.isBridgePaused() || !appointed || t.amount > controller.getMaxBridgeMintAmount()
            || !token.associated(recipient) || (fee != 0 && !token.associated(fees));
    }

    function step(uint256 seed) external {
        if (_flights.length == 0) return;
        uint256 index = seed % _flights.length;
        Flight storage flight = _flights[index];
        Bridge.Transfer memory t = flight.transfer;
        (Bridge source, Bridge destination) = flight.fromHedera ? (hedera, ethereum) : (ethereum, hedera);
        bytes32 id = source.computeTransferId(t);
        uint256 time = vm.getBlockTimestamp();
        uint8 stage = flight.stage;

        // Refunds go to the depositor and need nothing from the controller: maintenance never stops them.
        if (stage <= 1 && time >= t.refundAfter) {
            vm.chainId(uint64(source.localChainId()));
            source.refundDeposit(id);
            refunded += t.amount;
            flight.stage = stage == 0 ? 5 : 4;
        } else if (stage == 2 && time >= t.burnBefore) {
            vm.chainId(uint64(source.localChainId()));
            source.cancelProcessing(id);
            refunded += t.amount;
            flight.stage = 4;
        } else if (stage == 4) {
            if (time < t.burnBefore) return;
            Bridge.Receipt memory r = _receipt(t, "refund");
            Bridge.Certificate memory c =
                _cert(destination, destination.REFUND_FINALIZED(), t, keccak256(abi.encode(r)));
            destination.cancelRegistration(t, r, c);
            flight.stage = 5;
        } else if (stage <= 3) {
            bool held = _heldBack(flight, stage);
            uint256 fee = stage == 3 && !flight.fromHedera ? t.amount * controller.getBridgeFee() / 10_000 : 0;
            (bool ok,) = address(this).call(abi.encodeCall(this.relay, (index, stage)));
            assertEq(ok, !held, string.concat("a step at stage ", vm.toString(stage)));
            if (!ok) {
                ++heldBack;
                return;
            }
            if (stage == 3) {
                completed += t.amount;
                feesCollected += fee;
            }
            flight.stage = stage == 3 ? 5 : stage + 1;
        }
    }

    function wait(uint256 time) external {
        vm.warp(vm.getBlockTimestamp() + bound(time, 1, 10 minutes));
    }

    /// @dev Long enough for proposals and handovers to come due, and for some to expire.
    function waitDays(uint256 time) external {
        vm.warp(vm.getBlockTimestamp() + bound(time, 1 days, 4 days));
    }

    // ---------------------------------------------------------------- maintenance of the Hedera side

    function pause(bool on) external {
        vm.prank(on ? _pauser : controller.defaultAdmin());
        if (on) controller.pauseBridge();
        else controller.unpauseBridge();
    }

    /// @dev Lowered at once, raised by proposal. Within the range of the amounts that are under way.
    function mintLimit(uint256 limit) external {
        limit = bound(limit, 1, 2_000 * UNIT);
        uint256 current = controller.getMaxBridgeMintAmount();
        if (limit == current) return;
        vm.prank(controller.defaultAdmin());
        if (limit < current) controller.setMaxBridgeMintAmount(limit);
        else controller.proposeMaxBridgeMintAmount(limit);
    }

    function bridgeFee(uint256 fee) external {
        fee = bound(fee, 0, 200);
        uint256 current = controller.getBridgeFee();
        if (fee == current) return;
        vm.prank(controller.defaultAdmin());
        if (fee < current) controller.setBridgeFee(fee);
        else controller.proposeBridgeFee(fee);
    }

    function removeOrProposeBridge() external {
        bool removed = controller.getBridgeMinter() == address(0);
        vm.prank(controller.defaultAdmin());
        if (removed) controller.proposeBridgeMinter(address(hedera));
        else controller.clearBridgeMinter();
    }

    function changeValidators() external {
        Bridge.ValidatorConfig memory next;
        (next.groupB, next.groupA) = hedera.validators();
        (next.quorumA, next.quorumB) = (2, 2);
        vm.chainId(HEDERA);
        vm.prank(hedera.defaultAdmin());
        hedera.proposeValidators(next);
    }

    function beginHandover(bool ofTheBridge) external {
        address current = ofTheBridge ? hedera.defaultAdmin() : controller.defaultAdmin();
        address next = current == admin ? _secondAdmin : admin;
        vm.prank(current);
        if (ofTheBridge) hedera.beginDefaultAdminTransfer(next);
        else controller.beginDefaultAdminTransfer(next);
    }

    /// @dev Anything that waits: the four kinds of proposal and the two handovers. Each either takes
    ///      effect or is refused because it is not there, not ready, or expired.
    function activate() external {
        for (uint256 which; which < 6; ++which) {
            _activate(which);
        }
    }

    function _activate(uint256 which) private {
        vm.chainId(HEDERA);
        bytes4 result;
        if (which == 0) result = attempt(address(controller), abi.encodeCall(controller.activateBridgeMinter, ()));
        if (which == 1) {
            result = attempt(address(controller), abi.encodeCall(controller.activateMaxBridgeMintAmount, ()));
        }
        if (which == 2) result = attempt(address(controller), abi.encodeCall(controller.activateBridgeFee, ()));
        if (which == 3) result = attempt(address(hedera), abi.encodeCall(hedera.activateValidators, ()));
        if (which >= 4) {
            Bridge target = which == 4 ? Bridge(address(controller)) : hedera;
            (address next,) = target.pendingDefaultAdmin();
            if (next == address(0)) return;
            vm.prank(next);
            result = attempt(address(target), abi.encodeCall(target.acceptDefaultAdminTransfer, ()));
        }
        assertTrue(
            result == OK || result == Controller.ProposalNotReady.selector
                || result == Controller.ProposalExpired.selector || result == Controller.NoPendingBridgeMinter.selector
                || result == Controller.NoPendingMaxBridgeMintAmount.selector
                || result == Controller.NoPendingBridgeFee.selector || result == Bridge.NoPendingValidators.selector
                || result == IAccessControlDefaultAdminRules.AccessControlEnforcedDefaultAdminDelay.selector,
            string.concat("activation ", vm.toString(which), " failed with ", vm.toString(result))
        );
    }

    /// @dev The fee treasury or a recipient leaves the token, or comes back.
    function associate(bool treasury, bool on) external {
        address account = treasury ? fees : bob;
        if (token.associated(account) == on) return;
        vm.prank(account);
        if (on) token.associate();
        else token.dissociate();
    }

    function check() external view {
        // Each bridge holds exactly what is locked in it.
        assertEq(token.balanceOf(address(hedera)), hedera.totalLocked(), "locked on Hedera");
        assertEq(ethToken.balanceOf(address(ethereum)), ethereum.totalLocked(), "locked on Ethereum");
        // Nothing is minted that was not burned on the other side first.
        assertLe(hedera.totalMinted(), ethereum.totalBurned(), "minted on Hedera");
        assertLe(ethereum.totalMinted(), hedera.totalBurned(), "minted on Ethereum");
        // XFN on both chains, plus what is burned and not yet minted, never changes.
        uint256 underWay = hedera.totalBurned() - ethereum.totalMinted() + ethereum.totalBurned() - hedera.totalMinted();
        assertEq(token.totalSupply() + ethToken.totalSupply() + underWay, total, "supply on both chains");
        assertEq(hedera.totalMinted() + ethereum.totalMinted(), completed, "completed");
        assertEq(hedera.totalRefunded() + ethereum.totalRefunded(), refunded, "refunded");
        assertEq(token.balanceOf(address(controller)), 0, "controller holds nothing");
        // The treasury holds the fees of the mints on Hedera and nothing else, and the fee stays in bounds.
        assertEq(token.balanceOf(fees), feesCollected, "fees");
        assertLe(controller.getBridgeFee(), 200, "fee bound");
        // One administrator each, always one of the two.
        address a = controller.defaultAdmin();
        address b = hedera.defaultAdmin();
        assertTrue((a == admin || a == _secondAdmin) && (b == admin || b == _secondAdmin), "administrators");
    }
}

contract PairInvariantTest is Test {
    PairHandler private _handler;

    function setUp() public {
        _handler = new PairHandler();
        // Transfers move about three times as often as maintenance happens.
        bytes4[] memory selectors = new bytes4[](24);
        for (uint256 i; i < 4; ++i) {
            selectors[i] = PairHandler.lock.selector;
            selectors[4 + i] = PairHandler.wait.selector;
        }
        for (uint256 i; i < 7; ++i) {
            selectors[8 + i] = PairHandler.step.selector;
        }
        selectors[15] = PairHandler.waitDays.selector;
        selectors[16] = PairHandler.pause.selector;
        selectors[17] = PairHandler.mintLimit.selector;
        selectors[18] = PairHandler.bridgeFee.selector;
        selectors[19] = PairHandler.removeOrProposeBridge.selector;
        selectors[20] = PairHandler.changeValidators.selector;
        selectors[21] = PairHandler.beginHandover.selector;
        selectors[22] = PairHandler.activate.selector;
        selectors[23] = PairHandler.associate.selector;
        targetSelector(FuzzSelector({addr: address(_handler), selectors: selectors}));
        targetContract(address(_handler));
    }

    function invariantTransfersAndMaintenanceInAnyOrderKeepEveryTotal() public view {
        _handler.check();
    }
}
