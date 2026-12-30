// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Script, console} from "forge-std/Script.sol";
import {InterledgerBridge} from "../src/InterledgerBridge.sol";

/// @title Deterministic InterledgerBridge deployment
/// @notice Deploys one end of a bridge pair through the canonical CREATE2 factory.
///
/// @dev **The address is NOT the same on both chains, and cannot be.** Unlike the token, the
///      constructor takes `remoteChainId`, which is by definition different on each side of a
///      pair. Constructor arguments are part of the creation code, so the two ends hash to two
///      different addresses. CREATE2 is still worth using: it makes each address knowable before
///      a single wei is spent, and reproducible from the same inputs.
///
///      Everything below is an input to that address. Change any of it and you get a different
///      bridge:
///
///      - `admin` and `localToken`, which must be the same token the counterpart is paired with;
///      - `remoteChainId`, which differs per side;
///      - **the validator groups and quorums**, which are constructor arguments here. Rotating
///        validators later is `proposeValidators` / `activateValidators` (2-day delay), which does
///        not move the contract; but the
///        *initial* set is baked into the address, so deciding it is part of deciding where the
///        bridge lives.
///
///      Two ordering rules the deployment has to respect, neither of which this script can check
///      for the other chain:
///
///      1. `token.proposeChain(remoteChainId, CHAIN_TYPE_EVM)` and, after the token's 2-day
///         `CONFIG_DELAY`, `token.activateChain(remoteChainId)` must already have happened on this
///         chain before `setCounterpart` can succeed -- it reads the registered chain type, and an
///         unregistered chain has none, so every party is invalid for it. Registration is
///         permanent.
///      2. `setCounterpart` is one-shot and immutable. Pair only after BOTH ends are deployed and
///         their addresses have been read back from their chains, never from a prediction: a
///         wrong pairing cannot be undone, only abandoned.
///
///      Run `forge script script/DeployInterledgerBridge.s.sol --sig "predict()"` to print the
///      address and init-code hash for this side without broadcasting.
contract DeployInterledgerBridge is Script {
    error AdminRequired();
    error TokenRequired();
    error RemoteChainRequired();
    error ValidatorsRequired();
    error Create2FactoryMissing(address factory, uint256 chainId);
    error AddressMismatch(address expected, address actual);
    error AlreadyDeployedWithDifferentCode(address bridge);

    struct Config {
        bytes32 salt;
        address admin;
        address token;
        uint256 remoteChainId;
        InterledgerBridge.ValidatorConfig validators;
        // The bridge on this chain that the new one replaces and the remote bridge that one was paired
        // with, both as parties; zero when it replaces none.
        bytes32 predecessor;
        bytes32 predecessorCounterpart;
    }

    // ---------------------------------------------------------------------
    // CONFIGURATION
    // ---------------------------------------------------------------------

    /// @notice Read the deployment configuration from the environment.
    /// @dev `BRIDGE_SALT` is a free-form string, hashed here, so a runbook can carry something
    ///      readable. It is deliberately separate from the token's salt: they are different
    ///      contracts and reusing one salt for both only invites confusion.
    function config() public view returns (Config memory cfg) {
        cfg.salt = keccak256(bytes(vm.envString("BRIDGE_SALT")));
        cfg.admin = vm.envAddress("XFN_ADMIN");
        cfg.token = vm.envAddress("XFN_TOKEN");
        cfg.remoteChainId = vm.envUint("REMOTE_CHAIN_ID");

        if (cfg.admin == address(0)) revert AdminRequired();
        if (cfg.token == address(0)) revert TokenRequired();
        if (cfg.remoteChainId == 0) revert RemoteChainRequired();

        cfg.validators = InterledgerBridge.ValidatorConfig({
            groupA: vm.envAddress("VALIDATORS_A", ","),
            groupB: vm.envAddress("VALIDATORS_B", ","),
            quorumA: vm.envUint("QUORUM_A"),
            quorumB: vm.envUint("QUORUM_B")
        });

        // The constructor enforces the quorum arithmetic and rejects an address that appears in
        // both groups. Catching the empty case here gives a better message than a bare revert.
        if (cfg.validators.groupA.length == 0 || cfg.validators.groupB.length == 0) {
            revert ValidatorsRequired();
        }

        // Only when this bridge replaces another one to the same chain. The new bridge then mints what
        // was burned on the paired chain for the old one; see `mintInherited`.
        cfg.predecessor = vm.envOr("BRIDGE_PREDECESSOR", bytes32(0));
        cfg.predecessorCounterpart = vm.envOr("BRIDGE_PREDECESSOR_COUNTERPART", bytes32(0));
    }

    // ---------------------------------------------------------------------
    // PURE HELPERS
    // ---------------------------------------------------------------------

    /// @notice Creation code for a configuration, constructor arguments included.
    function initCode(Config memory cfg) public pure returns (bytes memory) {
        return abi.encodePacked(
            type(InterledgerBridge).creationCode,
            abi.encode(
                cfg.admin, cfg.token, cfg.remoteChainId, cfg.validators, cfg.predecessor, cfg.predecessorCounterpart
            )
        );
    }

    /// @notice The address `cfg` deploys to through `factory`.
    function computeAddress(address factory, Config memory cfg) public pure returns (address) {
        bytes32 hash = keccak256(abi.encodePacked(bytes1(0xff), factory, cfg.salt, keccak256(initCode(cfg))));
        return address(uint160(uint256(hash)));
    }

    /// @notice The address `cfg` deploys to through the canonical factory.
    function computeAddress(Config memory cfg) public pure returns (address) {
        return computeAddress(CREATE2_FACTORY, cfg);
    }

    // ---------------------------------------------------------------------
    // ENTRY POINTS
    // ---------------------------------------------------------------------

    /// @notice Print this side's address and init-code hash without broadcasting anything.
    function predict() public view returns (address bridge) {
        Config memory cfg = config();
        bridge = computeAddress(cfg);
        _report(cfg, bridge);
    }

    /// @notice Deploy this side of the pair, or report the existing deployment and stop.
    function run() public returns (InterledgerBridge bridge) {
        Config memory cfg = config();
        address predicted = computeAddress(cfg);
        _report(cfg, predicted);

        if (predicted.code.length != 0) {
            // Idempotent, so one command can be replayed over a list of chains.
            bridge = InterledgerBridge(predicted);
            if (bridge.localChainId() != block.chainid || bridge.counterpartChainId() != cfg.remoteChainId) {
                revert AlreadyDeployedWithDifferentCode(predicted);
            }
            console.log("Already deployed on this chain, nothing to do.");
            return bridge;
        }

        if (CREATE2_FACTORY.code.length == 0) {
            revert Create2FactoryMissing(CREATE2_FACTORY, block.chainid);
        }

        vm.startBroadcast();
        bridge = new InterledgerBridge{salt: cfg.salt}(
            cfg.admin, cfg.token, cfg.remoteChainId, cfg.validators, cfg.predecessor, cfg.predecessorCounterpart
        );
        vm.stopBroadcast();

        if (address(bridge) != predicted) revert AddressMismatch(predicted, address(bridge));
        console.log("Deployed InterledgerBridge at", address(bridge));
    }

    function _report(Config memory cfg, address predicted) private view {
        console.log("chainId          ", block.chainid);
        console.log("remoteChainId    ", cfg.remoteChainId);
        console.log("factory          ", CREATE2_FACTORY);
        console.log("admin            ", cfg.admin);
        console.log("token            ", cfg.token);
        console.log("groupA size      ", cfg.validators.groupA.length);
        console.log("groupB size      ", cfg.validators.groupB.length);
        console.log("quorumA          ", cfg.validators.quorumA);
        console.log("quorumB          ", cfg.validators.quorumB);
        console.log("replaces         ");
        console.logBytes32(cfg.predecessor);
        console.log("initCodeHash     ");
        console.logBytes32(keccak256(initCode(cfg)));
        console.log("predicted address", predicted);
    }
}
