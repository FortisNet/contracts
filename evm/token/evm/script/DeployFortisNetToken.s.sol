// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Script, console} from "forge-std/Script.sol";
import {FortisNetToken} from "../src/FortisNetToken.sol";

/// @title Deterministic XFN deployment
/// @notice Deploys `FortisNetToken` through the canonical CREATE2 factory so the token lands on the
///         same address on every chain.
///
/// @dev A CREATE2 address is `keccak256(0xff ++ factory ++ salt ++ keccak256(initCode))[12:]`. The
///      chain ID is not an input, so the address is identical everywhere **provided all three inputs
///      are**. That has three consequences, and getting any of them wrong silently produces a
///      different address rather than an error:
///
///      1. **Identical creation code.** The creation code embeds the constructor arguments *and* the
///         Solidity metadata hash, which covers the compiler version, optimizer settings and
///         `evm_version`. Deploy every chain from the same commit and the same `foundry.toml`. This
///         repository pins `solc 0.8.37`, `evm_version = "cancun"` and `optimizer_runs = 800`; change
///         any of them and previously deployed chains no longer match.
///      2. **Identical constructor arguments.** `admin` and `initialSupply` are part of the creation
///         code. `admin` must be the same address on every chain. `initialSupply` is the one-time
///         genesis mint to `admin` -- the token has no other administrative mint -- so it is
///         normally non-zero on exactly one chain and zero everywhere else. The two groups therefore
///         land on two different addresses: the genesis chain on one, every zero-supply chain on
///         another. Minting a non-zero supply on several chains multiplies the protocol-wide supply.
///      3. **The same factory.** `0x4e59b448...` is present on most chains but not all. The script
///         refuses to deploy if it is missing rather than falling back to a nonce-based address.
///
///      Run `forge script script/DeployFortisNetToken.s.sol --sig "predict()"` on any chain (or
///      none) to print the address and init-code hash before broadcasting anywhere.
contract DeployFortisNetToken is Script {
    // `CREATE2_FACTORY` is inherited from forge-std's CommonBase: Arachnid's deterministic
    // deployment proxy at 0x4e59b448..., which Foundry routes `new X{salt: ...}()` through when
    // broadcasting.

    error Create2FactoryMissing(address factory, uint256 chainId);
    error AdminRequired();
    error InitialSupplyAboveCap(uint256 initialSupply, uint256 maxSupply);
    error AddressMismatch(address expected, address actual);
    error AlreadyDeployedWithDifferentCode(address token);

    struct Config {
        bytes32 salt;
        address admin;
        /// @dev Genesis mint to `admin`, in the token's smallest units.
        uint256 initialSupply;
    }

    // ---------------------------------------------------------------------
    // PURE HELPERS (no broadcasting; safe to call from tests and from --sig)
    // ---------------------------------------------------------------------

    /// @notice Creation code for a given configuration, constructor arguments included.
    function initCode(Config memory config) public pure returns (bytes memory) {
        return abi.encodePacked(type(FortisNetToken).creationCode, abi.encode(config.admin, config.initialSupply));
    }

    /// @notice The address `config` will deploy to through `factory`.
    /// @dev Deliberately takes the factory as a parameter so tests can exercise the same arithmetic
    ///      against a local factory instead of the canonical one.
    function computeAddress(address factory, Config memory config) public pure returns (address) {
        bytes32 hash = keccak256(abi.encodePacked(bytes1(0xff), factory, config.salt, keccak256(initCode(config))));
        return address(uint160(uint256(hash)));
    }

    /// @notice The address `config` will deploy to through the canonical factory.
    function computeAddress(Config memory config) public pure returns (address) {
        return computeAddress(CREATE2_FACTORY, config);
    }

    // ---------------------------------------------------------------------
    // CONFIGURATION
    // ---------------------------------------------------------------------

    /// @notice Read the deployment configuration from the environment.
    /// @dev `XFN_SALT` is a free-form string rather than raw bytes32 so the salt is readable in a
    ///      runbook; it is hashed here. Use the same string on every chain. `XFN_INITIAL_SUPPLY` is
    ///      in whole XFN, not base units, so a runbook value cannot be off by six decimals; it is
    ///      required rather than defaulted so the genesis amount is always a deliberate decision.
    function config() public view returns (Config memory cfg) {
        cfg.salt = keccak256(bytes(vm.envString("XFN_SALT")));
        cfg.admin = vm.envAddress("XFN_ADMIN");
        uint256 wholeTokens = vm.envUint("XFN_INITIAL_SUPPLY");

        if (cfg.admin == address(0)) revert AdminRequired();
        // Checked in whole tokens before scaling so an absurd value cannot overflow the multiply.
        uint256 cap = 2_000_000_000;
        if (wholeTokens > cap) revert InitialSupplyAboveCap(wholeTokens, cap * 10 ** 6);
        cfg.initialSupply = wholeTokens * 10 ** 6;
    }

    // ---------------------------------------------------------------------
    // ENTRY POINTS
    // ---------------------------------------------------------------------

    /// @notice Print the address and init-code hash without broadcasting anything.
    function predict() public view returns (address token) {
        Config memory cfg = config();
        token = computeAddress(cfg);
        _report(cfg, token);
    }

    /// @notice Deploy XFN deterministically, or report the existing deployment and stop.
    function run() public returns (FortisNetToken token) {
        Config memory cfg = config();
        address predicted = computeAddress(cfg);
        _report(cfg, predicted);

        if (predicted.code.length != 0) {
            // Idempotent: re-running against an already-deployed chain is a no-op rather than a
            // revert, so one command can be replayed across a list of chains.
            token = FortisNetToken(predicted);
            if (token.decimals() != 6 || keccak256(bytes(token.symbol())) != keccak256("XFN")) {
                revert AlreadyDeployedWithDifferentCode(predicted);
            }
            console.log("Already deployed on this chain, nothing to do.");
            return token;
        }

        if (CREATE2_FACTORY.code.length == 0) {
            // Without the factory, `new X{salt}` would fall back to a nonce-derived address and
            // silently break the whole point of this script.
            revert Create2FactoryMissing(CREATE2_FACTORY, block.chainid);
        }

        vm.startBroadcast();
        token = new FortisNetToken{salt: cfg.salt}(cfg.admin, cfg.initialSupply);
        vm.stopBroadcast();

        if (address(token) != predicted) revert AddressMismatch(predicted, address(token));
        console.log("Deployed XFN at", address(token));
    }

    function _report(Config memory cfg, address predicted) private view {
        console.log("chainId          ", block.chainid);
        console.log("factory          ", CREATE2_FACTORY);
        console.logBytes32(cfg.salt);
        console.log("admin            ", cfg.admin);
        console.log("initialSupply    ", cfg.initialSupply);
        console.log("initCodeHash     ");
        console.logBytes32(keccak256(initCode(cfg)));
        console.log("predicted address", predicted);
    }
}
