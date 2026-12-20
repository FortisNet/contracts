// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {BridgeTestFixture} from "./helpers/BridgeTestFixture.sol";
import {InterledgerBridge as Bridge} from "../src/InterledgerBridge.sol";
import {FortisNetToken} from "../src/FortisNetToken.sol";

/// @dev Models honest independent attesters with synthetic receipts; does not model consensus/reorgs.
contract BridgeHandler is BridgeTestFixture {
    Bridge.Transfer[] private _pending;
    mapping(bytes32 => uint256) private _supplyAfterBurn;

    constructor() {
        setUp();
        // Seed balances on both chains so randomized reverse transfers are exercised from the outset.
        Bridge.Transfer memory transfer = _lock(500 * UNIT);
        _complete(ethBridge, baseBridge, transfer);
        _pending.push(transfer);
    }

    function lock(uint96 amountSeed, bool reverse) external {
        FortisNetToken localToken = reverse ? baseToken : ethToken;
        Bridge source = reverse ? baseBridge : ethBridge;
        uint256 balance = localToken.balanceOf(alice);
        if (balance == 0) return;
        Bridge.Transfer memory transfer = _lockOn(source, localToken, bound(amountSeed, 1, balance), alice);
        _pending.push(transfer);
    }

    function register(uint256 index) external {
        if (_pending.length == 0) return;
        Bridge.Transfer memory transfer = _pending[index % _pending.length];
        Bridge destination = _bridgeAt(transfer.destinationBridge);
        bytes32 id = destination.computeTransferId(transfer);
        if (destination.getRegistry(id).status != Bridge.RegistryStatus.None || block.timestamp >= transfer.refundAfter)
        {
            return;
        }
        _register(destination, transfer);
    }

    function process(uint256 index) external {
        if (_pending.length == 0) return;
        Bridge.Transfer memory transfer = _pending[index % _pending.length];
        Bridge source = _bridgeAt(transfer.sourceBridge);
        bytes32 id = source.computeTransferId(transfer);
        (Bridge.DepositStatus status,) = source.deposits(id);
        if (
            status != Bridge.DepositStatus.Locked || block.timestamp >= transfer.refundAfter
                || _bridgeAt(transfer.destinationBridge).getRegistry(id).status != Bridge.RegistryStatus.AwaitingBurn
        ) return;
        _process(source, id);
    }

    function burn(uint256 index) external {
        if (_pending.length == 0) return;
        Bridge.Transfer memory transfer = _pending[index % _pending.length];
        Bridge source = _bridgeAt(transfer.sourceBridge);
        bytes32 id = source.computeTransferId(transfer);
        (Bridge.DepositStatus status,) = source.deposits(id);
        if (status != Bridge.DepositStatus.Processing || block.timestamp >= transfer.burnBefore) return;
        _burn(source, id);
        _supplyAfterBurn[id] = source.token().totalSupply();
    }

    function mint(uint256 index) external {
        if (_pending.length == 0) return;
        Bridge.Transfer memory transfer = _pending[index % _pending.length];
        Bridge source = _bridgeAt(transfer.sourceBridge);
        Bridge destination = _bridgeAt(transfer.destinationBridge);
        bytes32 id = source.computeTransferId(transfer);
        (Bridge.DepositStatus status,) = source.deposits(id);
        if (
            status != Bridge.DepositStatus.Burned
                || destination.getRegistry(id).status != Bridge.RegistryStatus.AwaitingBurn
        ) return;
        vm.chainId(destination.localChainId());
        Bridge.BurnEvidence memory evidence = _evidenceFor(id, _supplyAfterBurn[id]);
        Bridge.Certificate memory certificate =
            _cert(destination, destination.BURN_FINALIZED(), id, keccak256(abi.encode(evidence)));
        destination.mintFromBurn(transfer, evidence, certificate);
    }

    function refund(uint256 index) external {
        if (_pending.length == 0) return;
        Bridge.Transfer memory transfer = _pending[index % _pending.length];
        Bridge source = _bridgeAt(transfer.sourceBridge);
        bytes32 id = source.computeTransferId(transfer);
        (Bridge.DepositStatus status,) = source.deposits(id);
        vm.chainId(source.localChainId());
        if (status == Bridge.DepositStatus.Locked && block.timestamp >= transfer.refundAfter) source.refundDeposit(id);
        if (status == Bridge.DepositStatus.Processing && block.timestamp >= transfer.burnBefore) {
            source.cancelProcessing(id);
        }
    }

    function advanceTime(uint32 elapsed) external {
        vm.warp(block.timestamp + bound(elapsed, 0, 30 minutes));
    }

    function assertConservationAndEscrowAccounting() external view {
        _assertConservation();
        uint256 lockedEth;
        uint256 lockedBase;
        for (uint256 i; i < _pending.length; ++i) {
            Bridge.Transfer memory transfer = _pending[i];
            Bridge source = _bridgeAt(transfer.sourceBridge);
            bytes32 id = source.computeTransferId(transfer);
            (Bridge.DepositStatus status,) = source.deposits(id);
            if (status == Bridge.DepositStatus.Locked || status == Bridge.DepositStatus.Processing) {
                if (transfer.sourceChainId == 1) lockedEth += transfer.amount;
                else lockedBase += transfer.amount;
            }
            if (_bridgeAt(transfer.destinationBridge).getRegistry(id).status == Bridge.RegistryStatus.Minted) {
                assertEq(uint256(status), uint256(Bridge.DepositStatus.Burned));
            }
        }
        assertEq(ethBridge.totalLocked(), lockedEth);
        assertEq(baseBridge.totalLocked(), lockedBase);
    }
}

contract InterledgerBridgeInvariantTest is StdInvariant, Test {
    BridgeHandler private _handler;

    function setUp() public {
        _handler = new BridgeHandler();
        bytes4[] memory selectors = new bytes4[](7);
        selectors[0] = BridgeHandler.lock.selector;
        selectors[1] = BridgeHandler.register.selector;
        selectors[2] = BridgeHandler.process.selector;
        selectors[3] = BridgeHandler.burn.selector;
        selectors[4] = BridgeHandler.mint.selector;
        selectors[5] = BridgeHandler.refund.selector;
        selectors[6] = BridgeHandler.advanceTime.selector;
        targetContract(address(_handler));
        targetSelector(FuzzSelector(address(_handler), selectors));
    }

    function invariantSupplyAndEscrowAccounting() public view {
        _handler.assertConservationAndEscrowAccounting();
    }
}
