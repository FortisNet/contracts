// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Test} from "forge-std/Test.sol";
import {InterledgerBridge as Bridge} from "../../src/InterledgerBridge.sol";
import {ChainTypes} from "../../src/ChainTypes.sol";
import {FortisNetToken} from "../../src/FortisNetToken.sol";
import {TokenConfig} from "./TokenConfig.sol";

using TokenConfig for FortisNetToken;

abstract contract BridgeTestFixture is Test {
    uint256 internal constant UNIT = 1e6;
    address internal alice = address(0xA11CE);
    address internal bob = address(0xB0B);
    bytes32 internal constant SECRET = bytes32(uint256(0x123456));
    FortisNetToken internal ethToken;
    FortisNetToken internal baseToken;
    Bridge internal ethBridge;
    Bridge internal baseBridge;

    function setUp() public {
        vm.warp(1000);
        vm.chainId(1);
        ethToken = new FortisNetToken(address(this), 1000 * UNIT);
        ethToken.transfer(alice, 1000 * UNIT);
        ethToken.registerChainAfterDelay(8453, ChainTypes.EVM);
        ethBridge = new Bridge(address(this), address(ethToken), 8453, _config(), bytes32(0), bytes32(0));
        vm.chainId(8453);
        baseToken = new FortisNetToken(address(this), 0);
        baseToken.registerChainAfterDelay(1, ChainTypes.EVM);
        baseBridge = new Bridge(address(this), address(baseToken), 1, _config(), bytes32(0), bytes32(0));
        baseBridge.setCounterpart(_party(address(ethBridge)), _party(address(ethToken)));
        baseToken.appointBridgeMinter(address(baseBridge));
        vm.chainId(1);
        ethBridge.setCounterpart(_party(address(baseBridge)), _party(address(baseToken)));
        ethToken.appointBridgeMinter(address(ethBridge));
    }

    /// @dev The version-1 transfer names every party as a `bytes32`; this is the EVM encoding.
    function _party(address account) internal pure returns (bytes32) {
        return ChainTypes.evmParty(account);
    }

    /// @dev The bridge deployed at an EVM party, for following a transfer back to its contracts.
    function _bridgeAt(bytes32 party) internal pure returns (Bridge) {
        return Bridge(ChainTypes.toEvmAddress(party));
    }

    function _complete(Bridge source, Bridge destination, Bridge.Transfer memory t) internal {
        bytes32 id = source.computeTransferId(t);
        _register(destination, t);
        _process(source, id);
        _burn(source, id);
        _mint(destination, t);
    }

    function _lock(uint256 amount) internal returns (Bridge.Transfer memory) {
        return _lockOn(ethBridge, ethToken, amount, alice);
    }

    function _lockOn(Bridge bridge, FortisNetToken localToken, uint256 amount, address recipient)
        internal
        returns (Bridge.Transfer memory)
    {
        return _lockOnMinimum(bridge, localToken, amount, amount, recipient);
    }

    function _lockOnMinimum(
        Bridge bridge,
        FortisNetToken localToken,
        uint256 amount,
        uint256 minimum,
        address recipient
    ) internal returns (Bridge.Transfer memory) {
        return _lockOnMinimumAndRecipient(bridge, localToken, amount, minimum, 0, recipient);
    }

    function _lockOnMinimumAndRecipient(
        Bridge bridge,
        FortisNetToken localToken,
        uint256 amount,
        uint256 minimum,
        uint256 minimumRecipientAmount,
        address recipient
    ) internal returns (Bridge.Transfer memory) {
        vm.chainId(bridge.localChainId());
        vm.startPrank(alice);
        localToken.approve(address(bridge), amount);
        bytes32 id = bridge.lockForBridge(
            _party(recipient),
            amount,
            minimum,
            minimumRecipientAmount,
            sha256(abi.encodePacked(SECRET)),
            uint64(block.timestamp + 30 minutes),
            uint64(block.timestamp + 90 minutes)
        );
        vm.stopPrank();
        return bridge.getTransfer(id);
    }

    function _register(Bridge destination, Bridge.Transfer memory t) internal {
        vm.chainId(destination.localChainId());
        Bridge.Receipt memory r = _receipt(1);
        Bridge.Certificate memory c =
            _cert(destination, destination.LOCK_FINALIZED(), destination.computeTransferId(t), keccak256(abi.encode(r)));
        destination.registerTransfer(t, r, c);
    }

    function _process(Bridge source, bytes32 id) internal {
        vm.chainId(source.localChainId());
        Bridge.Receipt memory r = _receipt(2);
        Bridge.Certificate memory c = _cert(source, source.REGISTRY_FINALIZED(), id, keccak256(abi.encode(r)));
        source.markProcessing(id, r, c);
    }

    function _burn(Bridge source, bytes32 id) internal {
        vm.chainId(source.localChainId());
        (, bytes32 receiptHash) = source.deposits(id);
        Bridge.Certificate memory c = _cert(source, source.AUTHORIZE_BURN(), id, receiptHash);
        source.burnTransfer(id, SECRET, c);
    }

    function _mint(Bridge destination, Bridge.Transfer memory t) internal {
        vm.chainId(destination.localChainId());
        Bridge.BurnEvidence memory evidence =
            _evidence(FortisNetToken(ChainTypes.toEvmAddress(t.sourceToken)).totalSupply());
        Bridge.Certificate memory c = _cert(
            destination, destination.BURN_FINALIZED(), destination.computeTransferId(t), keccak256(abi.encode(evidence))
        );
        destination.mintFromBurn(t, evidence, c);
    }

    function _cert(Bridge bridge, bytes32 stage, bytes32 id, bytes32 evidenceHash)
        internal
        view
        returns (Bridge.Certificate memory c)
    {
        c.epoch = bridge.validatorEpoch();
        c.validUntil = uint64(block.timestamp + 1 days);
        bytes32 digest = bridge.attestationDigest(stage, id, evidenceHash, c.epoch, c.validUntil);
        c.signaturesA = _signGroup(digest, 11, 12);
        c.signaturesB = _signGroup(digest, 21, 22);
    }

    function _signGroup(bytes32 digest, uint256 firstKey, uint256 secondKey)
        internal
        pure
        returns (bytes[] memory sigs)
    {
        sigs = new bytes[](2);
        if (vm.addr(firstKey) > vm.addr(secondKey)) (firstKey, secondKey) = (secondKey, firstKey);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(firstKey, digest);
        sigs[0] = abi.encodePacked(r, s, v);
        (v, r, s) = vm.sign(secondKey, digest);
        sigs[1] = abi.encodePacked(r, s, v);
    }

    /// @dev Rotate validators the only way the bridge allows: propose, wait out `CONFIG_DELAY`,
    ///      activate. Leaves the chain ID on the bridge's own chain.
    function _rotateValidators(Bridge bridge, Bridge.ValidatorConfig memory config) internal {
        vm.chainId(bridge.localChainId());
        bridge.proposeValidators(config);
        vm.warp(block.timestamp + bridge.CONFIG_DELAY());
        bridge.activateValidators();
    }

    function _config() internal pure returns (Bridge.ValidatorConfig memory c) {
        c.groupA = new address[](3);
        c.groupB = new address[](3);
        for (uint256 i; i < 3; ++i) {
            c.groupA[i] = vm.addr(11 + i);
            c.groupB[i] = vm.addr(21 + i);
        }
        c.quorumA = 2;
        c.quorumB = 2;
    }

    function _receipt(uint256 n) internal pure returns (Bridge.Receipt memory) {
        return Bridge.Receipt(keccak256(abi.encode("tx", n)), n, n + 100, keccak256(abi.encode("block", n)));
    }

    function _evidence(uint256 supply) internal pure returns (Bridge.BurnEvidence memory) {
        return Bridge.BurnEvidence(_receipt(3), supply);
    }

    function _evidenceFor(bytes32 uniqueId, uint256 supply) internal pure returns (Bridge.BurnEvidence memory) {
        return Bridge.BurnEvidence(
            Bridge.Receipt(
                keccak256(abi.encode("burn-transaction", uniqueId)),
                3,
                103,
                keccak256(abi.encode("burn-block", uniqueId))
            ),
            supply
        );
    }

    function _assertConservation() internal view {
        assertEq(
            ethToken.totalSupply() + baseToken.totalSupply() + ethBridge.totalBurned() + baseBridge.totalBurned(),
            1000 * UNIT + ethBridge.totalMinted() + baseBridge.totalMinted()
        );
        assertGe(ethToken.balanceOf(address(ethBridge)), ethBridge.totalLocked());
        assertGe(baseToken.balanceOf(address(baseBridge)), baseBridge.totalLocked());
    }
}
