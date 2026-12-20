// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script, console2} from "forge-std/Script.sol";
import {WalletRegistry} from "../src/WalletRegistry.sol";

/// @title DeployWalletRegistry
/// @notice Deterministic (CREATE2) deployer for {WalletRegistry}. The resulting
///         contract address depends ONLY on the salt and the creation bytecode,
///         so the same command yields the SAME address on Ethereum, BNB Chain,
///         and any other EVM network that has the canonical CREATE2 factory.
///
/// @dev    Foundry routes `new X{salt: ...}()` through the deterministic
///         deployment proxy at 0x4e59b44847b379578588920cA78FbF26c0B4956C
///         (a.k.a. the "Arachnid" singleton factory), which is pre-deployed on
///         Ethereum mainnet, BNB Chain, and most public EVM chains. Because
///         WalletRegistry has a no-arg constructor, its creation bytecode is
///         identical on every chain, so the CREATE2 address matches everywhere.
///
///     Usage (address is printed before broadcasting; run the same on each chain
///     — ethereum / bnb / base all have the CREATE2 factory):
///         forge script script/DeployWalletRegistry.s.sol \
///             --rpc-url ethereum --broadcast --verify
///         forge script script/DeployWalletRegistry.s.sol \
///             --rpc-url bnb --broadcast --verify
///         forge script script/DeployWalletRegistry.s.sol \
///             --rpc-url base --broadcast --verify
contract DeployWalletRegistry is Script {
    /// @dev The CREATE2 deployer Foundry uses for `new X{salt}` when broadcasting.
    address internal constant CREATE2_DEPLOYER =
        0x4e59b44847b379578588920cA78FbF26c0B4956C;

    /// @dev Default salt if $SALT is unset. Change this (and only this) to mint a
    ///      different deterministic address; keep it fixed to reproduce the same
    ///      address across chains and redeploys.
    bytes32 internal constant DEFAULT_SALT =
        keccak256(bytes("fortisnet.io/WalletRegistry/v1"));

    function run() external returns (WalletRegistry reg) {
        bytes32 salt = vm.envOr("SALT", DEFAULT_SALT);

        // Predict the address purely from salt + creation bytecode.
        bytes32 initCodeHash = keccak256(type(WalletRegistry).creationCode);
        address predicted = vm.computeCreate2Address(
            salt,
            initCodeHash,
            CREATE2_DEPLOYER
        );

        console2.log("Chain id:        ", block.chainid);
        console2.log("CREATE2 factory: ", CREATE2_DEPLOYER);
        console2.logBytes32(salt);
        console2.log("Predicted addr:  ", predicted);

        // Idempotent: if this exact address already holds code, we're done.
        if (predicted.code.length > 0) {
            console2.log("Already deployed at predicted address; skipping.");
            return WalletRegistry(predicted);
        }

        // Ensure the factory exists on this chain before we try to use it.
        require(
            CREATE2_DEPLOYER.code.length > 0,
            "CREATE2 factory missing on this chain: deploy the singleton factory first"
        );

        vm.startBroadcast();
        reg = new WalletRegistry{salt: salt}();
        vm.stopBroadcast();

        require(address(reg) == predicted, "deployed address != predicted");
        require(address(reg).code.length > 0, "no code at deployed address");

        console2.log("Deployed addr:   ", address(reg));
    }
}
