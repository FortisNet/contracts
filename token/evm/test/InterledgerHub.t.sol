// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {ChainTypes} from "../src/ChainTypes.sol";
import {FortisNetToken} from "../src/FortisNetToken.sol";
import {InterledgerBridge as Bridge} from "../src/InterledgerBridge.sol";
import {InterledgerHub as Hub} from "../src/InterledgerHub.sol";
import {HubTestFixture} from "./helpers/HubTestFixture.sol";
import {TokenConfig} from "./helpers/TokenConfig.sol";

using TokenConfig for FortisNetToken;

contract InterledgerHubTest is HubTestFixture {
    uint64 private constant XRPL = (1 << 32) + 144;
    uint64 private constant SOLANA = (1 << 32) + 501;

    // ------------------------------------------------------------------------ transfers with unmodified bridges

    function testSendsToEveryChainFromOneContract() public {
        bytes32 toBase = _lockOnHub(BASE, 100 * UNIT);
        bytes32 toAvax = _lockOnHub(AVAX, 30 * UNIT);
        assertEq(hub.totalLocked(), 130 * UNIT);
        _finishFromHub(toAvax);
        _finishFromHub(toBase);
        assertEq(tokens[BASE].balanceOf(bob), 100 * UNIT);
        assertEq(tokens[AVAX].balanceOf(bob), 30 * UNIT);
        assertEq(hubToken.totalSupply(), GENESIS - 130 * UNIT);
        assertEq(hub.getChain(BASE).supply, GENESIS + 100 * UNIT);
        assertEq(hub.getChain(AVAX).supply, 30 * UNIT);
        assertEq(hub.remoteSupply(), GENESIS + 130 * UNIT);
        assertEq(hub.totalLocked(), 0);
        assertEq(uint256(_status(toBase)), uint256(Hub.DepositStatus.Burned));
    }

    function testReceivesFromAChain() public {
        Hub.Transfer memory t = _lockOn(BASE, alice, bob, 250 * UNIT);
        assertEq(hub.computeTransferId(t), bridges[BASE].computeTransferId(_forBridge(t)));
        _finishToHub(t);
        assertEq(hubToken.balanceOf(bob), 250 * UNIT);
        assertEq(hub.getChain(BASE).supply, GENESIS - 250 * UNIT);
        assertEq(uint256(hub.registries(hub.computeTransferId(t))), uint256(Hub.RegistryStatus.Minted));
        assertEq(hubToken.totalSupply() + hub.remoteSupply(), 2 * GENESIS);
    }

    function testABurnIsMintedOnce() public {
        Hub.Transfer memory t = _lockOn(BASE, alice, bob, 10 * UNIT);
        _finishToHub(t);
        (Hub.BurnEvidence memory e, Hub.Certificate memory c) = _mintArguments(t, BASE, 1);
        vm.expectRevert(Hub.InvalidState.selector);
        hub.mintFromBurn(t, e, c);
        Hub.Receipt memory r = _receipt();
        c = _hubCert(BASE, 1, hub.LOCK_FINALIZED(), hub.computeTransferId(t), keccak256(abi.encode(r)));
        vm.expectRevert(Hub.InvalidState.selector);
        hub.registerTransfer(t, r, c);
    }

    function testRefundsBothWays() public {
        bytes32 locked = _lockOnHub(BASE, 40 * UNIT);
        bytes32 processing = _lockOnHub(BASE, 60 * UNIT);
        _registerFromHub(processing);
        _processOnHub(processing);
        vm.expectRevert(Hub.InvalidDeadline.selector);
        hub.refundDeposit(locked);
        vm.warp(block.timestamp + 30 minutes);
        hub.refundDeposit(locked);
        assertEq(uint256(_status(locked)), uint256(Hub.DepositStatus.Refunded));
        vm.expectRevert(Hub.InvalidState.selector);
        hub.refundDeposit(processing);
        vm.expectRevert(Hub.InvalidDeadline.selector);
        hub.cancelProcessing(processing);
        vm.warp(block.timestamp + 60 minutes);
        (, bytes32 receiptHash,) = hub.getDeposit(processing);
        Hub.Certificate memory c = _hubCert(BASE, 1, hub.AUTHORIZE_BURN(), processing, receiptHash);
        vm.expectRevert(Hub.InvalidDeadline.selector);
        hub.burnTransfer(processing, SECRET, c);
        hub.cancelProcessing(processing);
        assertEq(uint256(_status(processing)), uint256(Hub.DepositStatus.Cancelled));
        assertEq(hubToken.balanceOf(alice), GENESIS);
        assertEq(hub.totalLocked(), 0);
    }

    function testARegistrationIsCancelledAfterARefundAtTheSource() public {
        Hub.Transfer memory t = _lockOn(BASE, alice, bob, 10 * UNIT);
        _registerOnHub(t);
        bytes32 id = hub.computeTransferId(t);
        Hub.Receipt memory r = _receipt();
        Hub.Certificate memory c = _hubCert(BASE, 1, hub.REFUND_FINALIZED(), id, keccak256(abi.encode(r)));
        vm.expectRevert(Hub.InvalidDeadline.selector);
        hub.cancelRegistration(t, r, c);
        vm.warp(t.burnBefore);
        c = _hubCert(BASE, 1, hub.REFUND_FINALIZED(), id, keccak256(abi.encode(r)));
        hub.cancelRegistration(t, r, c);
        (Hub.BurnEvidence memory e, Hub.Certificate memory m) = _mintArguments(t, BASE, 1);
        vm.expectRevert(Hub.InvalidState.selector);
        hub.mintFromBurn(t, e, m);
    }

    function testRefusesWhatCannotBeSent() public {
        vm.startPrank(alice);
        hubToken.approve(address(hub), type(uint256).max);
        (uint64 refund, uint64 burn) = (uint64(block.timestamp + 1 hours), uint64(block.timestamp + 2 hours));
        bytes32 to = _party(bob);
        bytes32 h = _hashlock();
        vm.expectRevert(Hub.UnknownRoute.selector);
        hub.lockForBridge(10, to, UNIT, 0, h, refund, burn);
        vm.expectRevert(Hub.InvalidAmount.selector);
        hub.lockForBridge(BASE, to, 0, 0, h, refund, burn);
        vm.expectRevert(Hub.InvalidAmount.selector);
        hub.lockForBridge(BASE, to, UNIT, UNIT + 1, h, refund, burn);
        bytes32[4] memory parties =
            [bytes32(0), bytes32(uint256(1) << 200), _party(address(bridges[BASE])), _party(address(tokens[BASE]))];
        for (uint256 i; i < 4; ++i) {
            vm.expectRevert(Hub.InvalidParty.selector);
            hub.lockForBridge(BASE, parties[i], UNIT, 0, h, refund, burn);
        }
        vm.expectRevert(Hub.InvalidPreimage.selector);
        hub.lockForBridge(BASE, to, UNIT, 0, 0, refund, burn);
        vm.expectRevert(Hub.InvalidDeadline.selector);
        hub.lockForBridge(BASE, to, UNIT, 0, h, uint64(block.timestamp), burn);
        vm.expectRevert(Hub.InvalidDeadline.selector);
        hub.lockForBridge(BASE, to, UNIT, 0, h, refund, refund);
        vm.chainId(2);
        vm.expectRevert(Hub.WrongChain.selector);
        hub.lockForBridge(BASE, to, UNIT, 0, h, refund, burn);
    }

    function testRefusesATransferThatIsNotForThisHub() public {
        Hub.Transfer memory good = _lockOn(BASE, alice, bob, 10 * UNIT);
        for (uint256 i; i < 13; ++i) {
            Hub.Transfer memory t = abi.decode(abi.encode(good), (Hub.Transfer));
            if (i == 0) t.sourceChainId = AVAX;
            else if (i == 1) t.sourceBridge = _party(address(bridges[AVAX]));
            else if (i == 2) t.sourceToken = _party(address(tokens[AVAX]));
            else if (i == 3) t.destinationChainId = AVAX;
            else if (i == 4) t.destinationBridge = _party(bob);
            else if (i == 5) t.destinationToken = _party(bob);
            else if (i == 6) t.recipient = _party(address(hub));
            else if (i == 7) t.recipient = _party(address(hubToken));
            else if (i == 8) t.recipient = bytes32(uint256(1) << 200);
            else if (i == 9) t.depositor = bytes32(uint256(1) << 200);
            else if (i == 10) t.amount = 0;
            else if (i == 11) t.hashlock = 0;
            else t.burnBefore = t.refundAfter;
            Hub.Receipt memory r = _receipt();
            bytes32 id = hub.computeTransferId(t);
            Hub.Certificate memory c = _hubCert(BASE, 1, hub.LOCK_FINALIZED(), id, keccak256(abi.encode(r)));
            vm.expectRevert(i < 2 ? Hub.UnknownRoute.selector : Hub.InvalidTransfer.selector);
            hub.registerTransfer(t, r, c);
        }
    }

    function testBurnNeedsTheSecretAndGroupB() public {
        bytes32 id = _lockOnHub(BASE, 10 * UNIT);
        _processOnHub(id);
        (, bytes32 receiptHash,) = hub.getDeposit(id);
        Hub.Certificate memory c = _hubCert(BASE, 1, hub.AUTHORIZE_BURN(), id, receiptHash);
        vm.expectRevert(Hub.InvalidPreimage.selector);
        hub.burnTransfer(id, bytes32(uint256(1)), c);
        c.signaturesB = c.signaturesA;
        vm.expectRevert(Hub.InvalidSignature.selector);
        hub.burnTransfer(id, SECRET, c);
        c = _hubCert(BASE, 1, hub.AUTHORIZE_BURN(), id, keccak256("another registration"));
        vm.expectRevert(Hub.InvalidSignature.selector);
        hub.burnTransfer(id, SECRET, c);
    }

    /// @dev Chains without EVM accounts: 32-byte ones with nonces as large, and ones with destination tags.
    function testServesChainsWithOtherAccounts() public {
        bytes32 h = _hashlock(); // Before any expectRevert, which would take the hash as the next call.
        bytes32 wallet = keccak256("a Solana wallet");
        bytes32 tagged = ChainTypes.taggedParty(bytes20(bob), true, 7);
        bytes32 issuer = ChainTypes.taggedParty(bytes20(address(0x155)), false, 0);
        hubToken.registerChainAfterDelay(SOLANA, ChainTypes.RAW32);
        hubToken.registerChainAfterDelay(XRPL, ChainTypes.TAGGED20);
        _open(_routeConfig(SOLANA, keccak256("bridge"), keccak256("token"), 100 * UNIT));
        _open(_routeConfig(XRPL, issuer, issuer, 0));

        bytes32[2] memory recipients = [wallet, tagged];
        uint64[2] memory chains = [SOLANA, XRPL];
        for (uint256 i; i < 2; ++i) {
            vm.startPrank(alice);
            hubToken.approve(address(hub), 5 * UNIT);
            bytes32 id = hub.lockForBridge(
                chains[i],
                recipients[i],
                5 * UNIT,
                0,
                h,
                uint64(block.timestamp + 1 hours),
                uint64(block.timestamp + 2 hours)
            );
            vm.stopPrank();
            _processOnHub(id);
            _burnOnHub(id);
            (,, Hub.Transfer memory out) = hub.getDeposit(id);
            assertEq(out.recipient, recipients[i]);
            assertEq(out.destinationChainId, chains[i]);

            Hub.Transfer memory back = Hub.Transfer({
                sourceChainId: chains[i],
                sourceBridge: out.destinationBridge,
                sourceToken: out.destinationToken,
                destinationChainId: HUB,
                destinationBridge: _party(address(hub)),
                destinationToken: _party(address(hubToken)),
                nonce: type(uint256).max - i,
                depositor: recipients[i],
                recipient: _party(bob),
                amount: 5 * UNIT,
                minimumRecipientAmount: 0,
                hashlock: h,
                refundAfter: uint64(block.timestamp + 1 hours),
                burnBefore: uint64(block.timestamp + 2 hours)
            });
            _registerOnHub(back);
            _mintOnHub(back);
        }
        assertEq(hubToken.balanceOf(bob), 10 * UNIT);
        assertEq(hub.getChain(SOLANA).supply, 100 * UNIT);
        assertEq(hub.getChain(XRPL).supply, 0);
        // An XRP Ledger party is no wallet of a 20-byte chain, and the other way round.
        vm.expectRevert(Hub.InvalidParty.selector);
        hub.lockForBridge(BASE, tagged, UNIT, 0, h, uint64(block.timestamp + 1), uint64(block.timestamp + 2));
        vm.expectRevert(Hub.InvalidParty.selector);
        hub.lockForBridge(XRPL, wallet, UNIT, 0, h, uint64(block.timestamp + 1), uint64(block.timestamp + 2));
    }

    // ------------------------------------------------------------------------ one chain cannot hurt another

    function testValidatorsOfOneRouteAreNobodyOnAnother() public {
        Hub.Transfer memory t = _lockOn(BASE, alice, bob, 10 * UNIT);
        _registerOnHub(t);
        (Hub.BurnEvidence memory e, Hub.Certificate memory c) = _mintArguments(t, AVAX, 1);
        vm.expectRevert(Hub.InvalidSignature.selector);
        hub.mintFromBurn(t, e, c);

        (e, c) = _mintArguments(t, BASE, 1);
        c.signaturesA = c.signaturesB;
        vm.expectRevert(Hub.InvalidSignature.selector);
        hub.mintFromBurn(t, e, c);
        c.signaturesA = new bytes[](0);
        vm.expectRevert(Hub.InvalidCertificate.selector);
        hub.mintFromBurn(t, e, c);
        (e, c) = _mintArguments(t, BASE, 1);
        vm.warp(c.validUntil + 1);
        vm.expectRevert(Hub.InvalidCertificate.selector);
        hub.mintFromBurn(t, e, c);
    }

    /// @dev All of a chain's validators lie: they attest burns that never happened.
    function testAForgedTransferCannotExceedTheChainsSupply() public {
        _finishFromHub(_lockOnHub(AVAX, 30 * UNIT));
        Hub.Transfer memory forged = _forged(AVAX, 31 * UNIT, 1);
        Hub.Receipt memory r = _receipt();
        Hub.Certificate memory c =
            _hubCert(AVAX, 1, hub.LOCK_FINALIZED(), hub.computeTransferId(forged), keccak256(abi.encode(r)));
        vm.expectRevert(abi.encodeWithSelector(Hub.SupplyExceeded.selector, AVAX, 31 * UNIT, 30 * UNIT));
        hub.registerTransfer(forged, r, c);

        // Two that fit alone do not fit together.
        Hub.Transfer memory first = _forged(AVAX, 20 * UNIT, 2);
        Hub.Transfer memory second = _forged(AVAX, 20 * UNIT, 3);
        _registerOnHub(first);
        _registerOnHub(second);
        _mintOnHub(first);
        (Hub.BurnEvidence memory e, Hub.Certificate memory m) = _mintArguments(second, AVAX, 1);
        vm.expectRevert(abi.encodeWithSelector(Hub.SupplyExceeded.selector, AVAX, 20 * UNIT, 10 * UNIT));
        hub.mintFromBurn(second, e, m);
        assertEq(hub.getChain(BASE).supply, GENESIS, "the other chain's XFN is untouched");
    }

    function testTheDailyLimitSlowsWhatArrives() public {
        _limit(BASE, 100 * UNIT);
        Hub.Transfer memory large = _forged(BASE, 101 * UNIT, 1);
        Hub.Receipt memory r = _receipt();
        Hub.Certificate memory c =
            _hubCert(BASE, 1, hub.LOCK_FINALIZED(), hub.computeTransferId(large), keccak256(abi.encode(r)));
        vm.expectRevert(abi.encodeWithSelector(Hub.DailyLimitExceeded.selector, BASE, 101 * UNIT, 100 * UNIT));
        hub.registerTransfer(large, r, c);

        Hub.Transfer memory first = _forged(BASE, 80 * UNIT, 2);
        Hub.Transfer memory second = _forged(BASE, 50 * UNIT, 3);
        _registerOnHub(first);
        _registerOnHub(second);
        _mintOnHub(first);
        (Hub.BurnEvidence memory e, Hub.Certificate memory m) = _mintArguments(second, BASE, 1);
        vm.expectRevert(abi.encodeWithSelector(Hub.DailyLimitExceeded.selector, BASE, 50 * UNIT, 20 * UNIT));
        hub.mintFromBurn(second, e, m);
        vm.warp(block.timestamp + 12 hours);
        assertEq(hub.availableToday(BASE), 70 * UNIT);
        _mintOnHub(second);
        assertEq(hub.availableToday(BASE), 20 * UNIT);
        vm.warp(block.timestamp + 10 days);
        assertEq(hub.availableToday(BASE), 100 * UNIT, "it never exceeds the limit");
    }

    function testSendingToAndFroUsesUpNoLimit() public {
        _limit(BASE, 100 * UNIT);
        for (uint256 i; i < 3; ++i) {
            Hub.Transfer memory t = _lockOn(BASE, alice, alice, 100 * UNIT);
            _finishToHub(t);
            assertEq(hub.availableToday(BASE), 0);
            _finishFromHub(_lockOnHub(BASE, 100 * UNIT));
            assertEq(hub.availableToday(BASE), 100 * UNIT);
            vm.prank(bob);
            tokens[BASE].transfer(alice, 100 * UNIT);
        }
    }

    function testRegistrationRefusesWhatTheTokenWouldNotMint() public {
        Hub.Transfer memory t = _lockOn(BASE, alice, bob, 100 * UNIT);
        hubToken.setMaxBridgeMintAmount(99 * UNIT);
        Hub.Receipt memory r = _receipt();
        Hub.Certificate memory c =
            _hubCert(BASE, 1, hub.LOCK_FINALIZED(), hub.computeTransferId(t), keccak256(abi.encode(r)));
        vm.expectRevert(Hub.InvalidAmount.selector);
        hub.registerTransfer(t, r, c);
        vm.warp(t.refundAfter);
        c = _hubCert(BASE, 1, hub.LOCK_FINALIZED(), hub.computeTransferId(t), keccak256(abi.encode(r)));
        vm.expectRevert(Hub.InvalidDeadline.selector);
        hub.registerTransfer(t, r, c);
    }

    function testAPausedRouteStopsAloneAndStillRefunds() public {
        bytes32 h = _hashlock(); // Before any expectRevert, which would take the hash as the next call.
        bytes32 routeId = hub.routeIdOf(BASE, _party(address(bridges[BASE])));
        bytes32 outgoing = _lockOnHub(BASE, 10 * UNIT);
        Hub.Transfer memory arriving = _lockOn(BASE, alice, bob, 20 * UNIT);
        _registerOnHub(arriving);
        _burnOn(arriving);
        hub.setGuardian(bob);
        vm.prank(alice);
        vm.expectRevert(Hub.NotAdminOrGuardian.selector);
        hub.pauseRoute(routeId);
        vm.prank(bob);
        hub.pauseRoute(routeId);

        bytes memory paused = abi.encodeWithSelector(Hub.RoutePaused.selector, routeId);
        (Hub.BurnEvidence memory e, Hub.Certificate memory c) = _mintArguments(arriving, BASE, 1);
        vm.expectRevert(paused);
        hub.mintFromBurn(arriving, e, c);
        Hub.Receipt memory r = _receipt();
        c = _hubCert(BASE, 1, hub.REGISTRY_FINALIZED(), outgoing, keccak256(abi.encode(r)));
        vm.expectRevert(paused);
        hub.markProcessing(outgoing, r, c);
        vm.expectRevert(paused);
        hub.lockForBridge(BASE, _party(bob), 1, 0, h, uint64(block.timestamp + 1), uint64(block.timestamp + 2));
        _finishFromHub(_lockOnHub(AVAX, 5 * UNIT));
        vm.warp(block.timestamp + 30 minutes);
        hub.refundDeposit(outgoing);

        vm.prank(bob);
        vm.expectRevert(Hub.NotAdmin.selector);
        hub.unpauseRoute(routeId);
        hub.unpauseRoute(routeId);
        _mintOnHub(arriving);
        assertEq(hubToken.balanceOf(bob), 20 * UNIT);
    }

    // ------------------------------------------------------------------------ governance

    function testReplacesAChainsBridge() public {
        (refundWindow, burnWindow) = (5 days, 6 days); // Longer than the wait for the new route.
        bytes32 outgoing = _lockOnHub(BASE, 10 * UNIT);
        Hub.Transfer memory registered = _lockOn(BASE, alice, bob, 20 * UNIT);
        _registerOnHub(registered);
        Hub.Transfer memory late = _lockOn(BASE, alice, bob, 30 * UNIT);

        // The new bridge pays out the same token. Its supply is known already, so none is declared.
        Hub.RouteConfig memory config = _routeConfig(BASE, _party(address(0xB2)), _party(address(tokens[BASE])), 0);
        config.validators = _hubConfig(77);
        hub.proposeRoute(config);
        vm.warp(block.timestamp + 2 days);
        hub.activateRoute(config);
        bytes32 routeId = hub.routeIdOf(BASE, config.bridge);
        assertEq(hub.getChain(BASE).activeRoute, routeId);
        assertEq(hub.getChain(BASE).supply, GENESIS);
        assertEq(hub.chains().length, 2);

        _finishFromHub(outgoing);
        _burnOn(registered);
        _mintOnHub(registered);
        Hub.Receipt memory r = _receipt();
        Hub.Certificate memory c =
            _hubCert(BASE, 1, hub.LOCK_FINALIZED(), hub.computeTransferId(late), keccak256(abi.encode(r)));
        vm.expectRevert(abi.encodeWithSelector(Hub.RouteReplaced.selector, routeId));
        hub.registerTransfer(late, r, c);
        (,, Hub.Transfer memory next) = hub.getDeposit(_lockOnHub(BASE, UNIT));
        assertEq(next.destinationBridge, config.bridge);

        // A bridge is used for one route only, so an old one cannot come back with other terms.
        Hub.RouteConfig memory old = _routeConfig(BASE, _party(address(bridges[BASE])), config.token, 0);
        vm.expectRevert(Hub.InvalidConfiguration.selector);
        hub.proposeRoute(old);
    }

    function testRefusesRoutesThatCannotWork() public {
        Hub.RouteConfig memory c = _routeConfig(10, _party(address(1)), _party(address(2)), 0);
        vm.expectRevert(Hub.InvalidConfiguration.selector); // Not registered on the token.
        hub.proposeRoute(c);
        hubToken.registerChainAfterDelay(10, ChainTypes.EVM);
        hub.proposeRoute(c);
        for (uint256 i; i < 13; ++i) {
            c = _routeConfig(10, _party(address(1)), _party(address(2)), 0);
            if (i == 0) c.bridge = 0;
            else if (i == 1) c.token = bytes32(uint256(1) << 200);
            else if (i == 2) c.validators.quorumA = 0;
            else if (i == 3) c.validators.quorumB = 4;
            else if (i == 4) c.validators.groupA[1] = address(0);
            else if (i == 5) c.validators.groupB[1] = c.validators.groupA[0];
            else if (i == 6) c.validators.groupA[1] = c.validators.groupA[0];
            else if (i == 7) c.validators.groupA = new address[](33);
            else if (i == 8) c.validators.groupB = new address[](33);
            else if (i == 9) c.limits.dailyLimit = 0;
            else if (i == 10) c.limits.dailyLimit = hub.MAX_SUPPLY() + 1;
            else if (i == 11) c.limits.addedSupply = type(uint256).max;
            // All chains together may never have more than two billion.
            else c.limits.addedSupply = hub.MAX_SUPPLY() - 2 * GENESIS + 1;
            vm.expectRevert(Hub.InvalidConfiguration.selector);
            hub.proposeRoute(c);
        }
        c = _routeConfig(10, _party(address(1)), _party(address(2)), hub.MAX_SUPPLY() - 2 * GENESIS);
        _open(c);
        assertEq(hub.remoteSupply() + hubToken.totalSupply(), hub.MAX_SUPPLY());
    }

    function testProposalsWaitExpireAndCanBeCancelled() public {
        bytes32 routeId = hub.routeIdOf(BASE, _party(address(bridges[BASE])));
        bytes32 other = hub.routeIdOf(AVAX, _party(address(bridges[AVAX])));
        Hub.ValidatorConfig memory next = _hubConfig(500);
        vm.prank(alice);
        vm.expectRevert(Hub.NotAdmin.selector);
        hub.proposeValidators(routeId, next);
        vm.expectRevert(Hub.NoProposal.selector);
        hub.activateValidators(routeId, next);
        hub.proposeValidators(routeId, next);
        uint48 readyAt = uint48(block.timestamp + 2 days);
        vm.warp(readyAt - 1);
        vm.expectRevert(abi.encodeWithSelector(Hub.ProposalNotReady.selector, readyAt));
        hub.activateValidators(routeId, next);
        vm.warp(readyAt);
        vm.expectRevert(Hub.NoProposal.selector); // Other values than proposed.
        hub.activateValidators(routeId, _hubConfig(501));
        vm.expectRevert(Hub.NoProposal.selector); // The same values for another route.
        hub.activateValidators(other, next);
        vm.warp(readyAt + 7 days + 1);
        vm.expectRevert(abi.encodeWithSelector(Hub.ProposalExpired.selector, readyAt + 7 days));
        hub.activateValidators(routeId, next);

        // A new proposal replaces the old one and starts the wait again.
        hub.proposeValidators(routeId, _hubConfig(501));
        vm.warp(block.timestamp + 1 days);
        hub.proposeValidators(routeId, next);
        vm.warp(block.timestamp + 1 days);
        vm.expectRevert(Hub.NoProposal.selector);
        hub.activateValidators(routeId, _hubConfig(501));
        bytes32 slot = hub.validatorsSlot(routeId);
        hub.setGuardian(bob);
        vm.prank(alice);
        vm.expectRevert(Hub.NotAdminOrGuardian.selector);
        hub.cancelProposal(slot);
        vm.prank(bob);
        hub.cancelProposal(slot);
        vm.warp(block.timestamp + 1 days);
        vm.expectRevert(Hub.NoProposal.selector);
        hub.activateValidators(routeId, next);
        vm.expectRevert(Hub.NoProposal.selector);
        hub.cancelProposal(slot);
    }

    function testNewValidatorsVoidOldCertificatesButNoTransfer() public {
        bytes32 routeId = hub.routeIdOf(BASE, _party(address(bridges[BASE])));
        Hub.Transfer memory t = _lockOn(BASE, alice, bob, 10 * UNIT);
        _registerOnHub(t);
        hub.proposeValidators(routeId, _hubConfig(500));
        vm.warp(block.timestamp + 2 days);
        (Hub.BurnEvidence memory e, Hub.Certificate memory old) = _mintArguments(t, BASE, 1);
        vm.prank(alice); // Anyone may activate.
        hub.activateValidators(routeId, _hubConfig(500));
        vm.expectRevert(Hub.InvalidCertificate.selector);
        hub.mintFromBurn(t, e, old);
        (e, old) = _mintArguments(t, BASE, 2);
        vm.expectRevert(Hub.InvalidSignature.selector);
        hub.mintFromBurn(t, e, old);
        (Hub.BurnEvidence memory e2, Hub.Certificate memory c) = _mintArguments(t, 500, 2);
        hub.mintFromBurn(t, e2, c);
        assertEq(hub.getRoute(routeId).epoch, 2);
        assertEq(hub.getRoute(hub.routeIdOf(AVAX, _party(address(bridges[AVAX])))).epoch, 1);
    }

    function testLimitsChange() public {
        vm.expectRevert(Hub.UnknownRoute.selector);
        hub.proposeLimits(10, Hub.ChainLimits(0, 1));
        vm.expectRevert(Hub.InvalidConfiguration.selector);
        hub.lowerDailyLimit(BASE, uint128(DAILY));
        Hub.Transfer memory t = _lockOn(BASE, alice, bob, 100 * UNIT);
        _finishToHub(t);
        hub.lowerDailyLimit(BASE, uint128(150 * UNIT));
        assertEq(hub.availableToday(BASE), 50 * UNIT, "what was used today stays used");
        hub.lowerDailyLimit(BASE, uint128(90 * UNIT));
        assertLt(hub.availableToday(BASE), 50 * UNIT);

        Hub.ChainLimits memory more = Hub.ChainLimits(7 * UNIT, 9000 * UNIT);
        hub.proposeLimits(BASE, more);
        vm.warp(block.timestamp + 2 days);
        hub.activateLimits(BASE, more);
        assertEq(hub.getChain(BASE).supply, GENESIS - 93 * UNIT);
        assertEq(hub.getChain(BASE).dailyLimit, 9000 * UNIT);
        vm.expectRevert(Hub.NoProposal.selector);
        hub.activateLimits(BASE, more);
        hub.proposeLimits(BASE, more);
        vm.warp(block.timestamp + 2 days);
        hub.lowerDailyLimit(BASE, 1);
        vm.expectRevert(Hub.NoProposal.selector);
        hub.activateLimits(BASE, more);
    }

    function testLowersWhatAChainMaySendBack() public {
        Hub.Transfer memory t = _lockOn(BASE, alice, bob, 100 * UNIT);
        _registerOnHub(t);
        _burnOn(t);
        Hub.ChainLimits memory more = Hub.ChainLimits(50 * UNIT, DAILY);
        hub.proposeLimits(BASE, more);
        vm.warp(block.timestamp + 2 days);

        vm.expectEmit(address(hub));
        emit Hub.SupplyLowered(BASE, GENESIS - 60 * UNIT, 60 * UNIT);
        hub.lowerSupply(BASE, uint128(GENESIS - 60 * UNIT));
        assertEq(hub.getChain(BASE).supply, 60 * UNIT);
        assertEq(hub.getChain(BASE).dailyLimit, DAILY);
        assertEq(hub.remoteSupply(), 60 * UNIT);
        vm.expectRevert(Hub.NoProposal.selector);
        hub.activateLimits(BASE, more);

        // XFN that is burned already is not lost. It waits until governance raises the amount again.
        (Hub.BurnEvidence memory e, Hub.Certificate memory c) = _mintArguments(t, BASE, 1);
        vm.expectRevert(abi.encodeWithSelector(Hub.SupplyExceeded.selector, BASE, 100 * UNIT, 60 * UNIT));
        hub.mintFromBurn(t, e, c);
        hub.proposeLimits(BASE, more);
        vm.warp(block.timestamp + 2 days);
        hub.activateLimits(BASE, more);
        _mintOnHub(t);
        assertEq(hub.getChain(BASE).supply, 10 * UNIT);
    }

    function testRefusesToLowerWhatIsNotThere() public {
        vm.expectRevert(Hub.InvalidAmount.selector);
        hub.lowerSupply(BASE, 0);
        vm.expectRevert(abi.encodeWithSelector(Hub.SupplyExceeded.selector, BASE, GENESIS + 1, GENESIS));
        hub.lowerSupply(BASE, uint128(GENESIS + 1));
        vm.expectRevert(abi.encodeWithSelector(Hub.SupplyExceeded.selector, uint64(10), 1, 0));
        hub.lowerSupply(10, 1);
        hub.setGuardian(bob);
        vm.prank(bob);
        vm.expectRevert(Hub.NotAdmin.selector);
        hub.lowerSupply(BASE, 1);
    }

    function testAHandoverLeavesThePreviousAdministratorNothing() public {
        bytes32 routeId = hub.routeIdOf(BASE, _party(address(bridges[BASE])));
        hub.proposeAdmin(bob);
        hub.proposeValidators(routeId, _hubConfig(500));
        vm.warp(block.timestamp + 2 days);
        vm.expectRevert(Hub.NotAdmin.selector);
        hub.activateAdmin(bob);
        vm.prank(bob);
        hub.activateAdmin(bob);
        assertEq(hub.admin(), bob);
        assertEq(hub.guardian(), bob);
        vm.expectRevert(Hub.NoProposal.selector);
        hub.activateValidators(routeId, _hubConfig(500));
        vm.expectRevert(Hub.NotAdminOrGuardian.selector);
        hub.pauseRoute(routeId);

        vm.startPrank(bob);
        hub.setGuardian(alice);
        vm.expectRevert(Hub.InvalidConfiguration.selector);
        hub.proposeAdmin(address(0));
        hub.proposeAdmin(address(this));
        vm.stopPrank();
        vm.warp(block.timestamp + 2 days);
        hub.activateAdmin(address(this));
        assertEq(hub.guardian(), alice, "a separate guardian stays");
    }

    function testRecoversOnlyWhatIsNotLocked() public {
        _lockOnHub(BASE, 10 * UNIT);
        vm.expectRevert(Hub.InvalidAmount.selector);
        hub.recoverExcess(bob);
        vm.prank(alice);
        hubToken.transfer(address(hub), 3 * UNIT);
        vm.prank(bob);
        vm.expectRevert(Hub.NotAdmin.selector);
        hub.recoverExcess(bob);
        hub.recoverExcess(bob);
        assertEq(hubToken.balanceOf(bob), 3 * UNIT);
        assertEq(hubToken.balanceOf(address(hub)), hub.totalLocked());
    }

    function testAHubThatIsNotTheMinterCanOnlyRefund() public {
        bytes32 h = _hashlock(); // Before any expectRevert, which would take the hash as the next call.
        bytes32 id = _lockOnHub(BASE, 10 * UNIT);
        _processOnHub(id);
        hubToken.clearBridgeMinter();
        (, bytes32 receiptHash,) = hub.getDeposit(id);
        Hub.Certificate memory c = _hubCert(BASE, 1, hub.AUTHORIZE_BURN(), id, receiptHash);
        vm.expectRevert();
        hub.burnTransfer(id, SECRET, c);
        vm.warp(block.timestamp + 90 minutes);
        hub.cancelProcessing(id);
        assertEq(hubToken.balanceOf(alice), GENESIS);
        // With a transfer fee it would receive less than the transfer says, so it takes nothing.
        hubToken.setTreasury(bob);
        hubToken.setTransferFee(100);
        vm.startPrank(alice);
        hubToken.approve(address(hub), UNIT);
        vm.expectRevert(Hub.InvalidAmount.selector);
        hub.lockForBridge(BASE, _party(bob), UNIT, 0, h, uint64(block.timestamp + 1), uint64(block.timestamp + 2));
    }

    function testRefusesABadConstruction() public {
        vm.expectRevert(Hub.InvalidConfiguration.selector);
        new Hub(address(0), address(hubToken));
        vm.expectRevert(Hub.InvalidConfiguration.selector);
        new Hub(bob, alice);
    }

    // ------------------------------------------------------------------------ helpers

    function _limit(uint64 chainId, uint256 limit) private {
        hub.lowerDailyLimit(chainId, uint128(limit));
    }

    /// @dev A transfer nobody made, as dishonest validators would present it.
    function _forged(uint64 chainId, uint256 amount, uint256 number) private view returns (Hub.Transfer memory) {
        return Hub.Transfer({
            sourceChainId: chainId,
            sourceBridge: _party(address(bridges[chainId])),
            sourceToken: _party(address(tokens[chainId])),
            destinationChainId: HUB,
            destinationBridge: _party(address(hub)),
            destinationToken: _party(address(hubToken)),
            nonce: 1_000_000 + number,
            depositor: _party(alice),
            recipient: _party(bob),
            amount: amount,
            minimumRecipientAmount: 0,
            hashlock: _hashlock(),
            refundAfter: uint64(block.timestamp + 30 minutes),
            burnBefore: uint64(block.timestamp + 90 minutes)
        });
    }
}
