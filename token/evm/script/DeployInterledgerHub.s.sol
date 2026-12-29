// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Script, console} from "forge-std/Script.sol";
import {ChainTypes} from "../src/ChainTypes.sol";
import {HubForwarder} from "../src/HubForwarder.sol";
import {IHubToken, InterledgerHub} from "../src/InterledgerHub.sol";

/// @title Deployment of the hub and its forwarder
/// @notice `predict` shows both addresses and sends nothing. `run` deploys what is missing, so it can be repeated.
///         `route` prints the administrator's calls that open a route; it sends nothing either.
/// @dev Both addresses follow from the salt, the administrator and the token, through the canonical CREATE2 factory.
///      Neither depends on validators or on other chains, so the bridges elsewhere can be prepared before the hub exists.
///      Deploying gives the hub no power: the token's administrator has to appoint it. See `docs/hub.md`.
contract DeployInterledgerHub is Script {
    error MissingSetting(string name);
    error Create2FactoryMissing(uint256 chainId);
    error AddressMismatch(address expected, address actual);
    error NotTheToken(address token);

    struct Config {
        bytes32 salt;
        address admin;
        address token;
    }

    function config() public view returns (Config memory cfg) {
        cfg = Config(keccak256(bytes(vm.envString("HUB_SALT"))), vm.envAddress("XFN_ADMIN"), vm.envAddress("XFN_TOKEN"));
        if (cfg.admin == address(0)) revert MissingSetting("XFN_ADMIN");
        if (cfg.token == address(0)) revert MissingSetting("XFN_TOKEN");
    }

    function addresses(Config memory cfg) public pure returns (address hub, address forwarder) {
        hub = _create2(cfg.salt, abi.encodePacked(type(InterledgerHub).creationCode, abi.encode(cfg.admin, cfg.token)));
        forwarder = _create2(cfg.salt, abi.encodePacked(type(HubForwarder).creationCode, abi.encode(hub)));
    }

    function _create2(bytes32 salt, bytes memory initCode) private pure returns (address) {
        return address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), CREATE2_FACTORY, salt, keccak256(initCode)))))
        );
    }

    function predict() public view returns (address hub, address forwarder) {
        Config memory cfg = config();
        (hub, forwarder) = addresses(cfg);
        console.log("chain        ", block.chainid);
        console.log("administrator", cfg.admin);
        console.log("token        ", cfg.token);
        console.log("hub          ", hub, hub.code.length == 0 ? "" : "(deployed)");
        console.log("forwarder    ", forwarder, forwarder.code.length == 0 ? "" : "(deployed)");
    }

    function run() public returns (InterledgerHub hub, HubForwarder forwarder) {
        Config memory cfg = config();
        (address hubAt, address forwarderAt) = predict();
        if (CREATE2_FACTORY.code.length == 0) revert Create2FactoryMissing(block.chainid);
        // The constructor only sees that there is a contract. This sees that it is XFN.
        if (cfg.token.code.length == 0 || IHubToken(cfg.token).getMaxBridgeMintAmount() == 0) {
            revert NotTheToken(cfg.token);
        }
        vm.startBroadcast();
        if (hubAt.code.length == 0) new InterledgerHub{salt: cfg.salt}(cfg.admin, cfg.token);
        if (forwarderAt.code.length == 0) new HubForwarder{salt: cfg.salt}(InterledgerHub(hubAt));
        vm.stopBroadcast();
        (hub, forwarder) = (InterledgerHub(hubAt), HubForwarder(forwarderAt));
        if (address(hub.token()) != cfg.token) revert AddressMismatch(cfg.token, address(hub.token()));
        if (address(forwarder.hub()) != hubAt) revert AddressMismatch(hubAt, address(forwarder.hub()));
    }

    /// @notice The two calls that open a route, for a Safe or a Timelock: propose it, and two days later activate it.
    /// @dev Amounts are in whole XFN. The chain has to be registered on the token first.
    function route() public view returns (bytes memory proposal, bytes memory activation) {
        InterledgerHub.RouteConfig memory r;
        r.chainId = uint64(vm.envUint("REMOTE_CHAIN_ID"));
        r.bridge = vm.envBytes32("REMOTE_BRIDGE");
        r.token = vm.envBytes32("REMOTE_TOKEN");
        r.limits = InterledgerHub.ChainLimits(vm.envUint("REMOTE_SUPPLY") * 1e6, vm.envUint("DAILY_LIMIT") * 1e6);
        r.validators = InterledgerHub.ValidatorConfig(
            vm.envAddress("VALIDATORS_A", ","),
            vm.envAddress("VALIDATORS_B", ","),
            vm.envUint("QUORUM_A"),
            vm.envUint("QUORUM_B")
        );
        (address hub,) = addresses(config());
        uint8 chainType = IHubToken(vm.envAddress("XFN_TOKEN")).getChainType(r.chainId);
        proposal = abi.encodeCall(InterledgerHub.proposeRoute, (r));
        activation = abi.encodeCall(InterledgerHub.activateRoute, (r));
        console.log("send to          ", hub);
        console.log("route ID         ", vm.toString(keccak256(abi.encode(r.chainId, r.bridge))));
        console.log("chain type       ", chainType, chainType == ChainTypes.UNREGISTERED ? "NOT REGISTERED YET" : "");
        console.log("1. proposal, by the administrator:");
        console.logBytes(proposal);
        console.log("2. activation, by anyone after two days:");
        console.logBytes(activation);
    }
}
