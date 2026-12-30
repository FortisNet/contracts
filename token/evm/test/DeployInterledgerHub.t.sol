// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Test} from "forge-std/Test.sol";
import {DeployInterledgerHub} from "../script/DeployInterledgerHub.s.sol";
import {ChainTypes} from "../src/ChainTypes.sol";
import {FortisNetToken} from "../src/FortisNetToken.sol";
import {HubForwarder} from "../src/HubForwarder.sol";
import {InterledgerHub} from "../src/InterledgerHub.sol";
import {TokenConfig} from "./helpers/TokenConfig.sol";

using TokenConfig for FortisNetToken;

contract DeployInterledgerHubTest is Test {
    function testDeploysWherePredictedAndPreparesARoute() public {
        // Forge provides the canonical factory in tests, as the live chains have it.
        FortisNetToken token = new FortisNetToken(address(this), 0);
        DeployInterledgerHub script = new DeployInterledgerHub();
        // Tests run side by side and share their settings. `DeployFortisNetToken.t.sol` sets `XFN_ADMIN` too, so
        // both set the same address, or one would change the administrator between two steps of the other.
        address admin = makeAddr("adminSafe");
        vm.setEnv("HUB_SALT", "test hub");
        vm.setEnv("XFN_ADMIN", vm.toString(admin));
        vm.setEnv("XFN_TOKEN", vm.toString(address(token)));
        (address hubAt, address forwarderAt) = script.predict();
        assertEq(hubAt.code.length, 0);
        (InterledgerHub hub, HubForwarder forwarder) = script.run();
        assertEq(address(hub), hubAt);
        assertEq(address(forwarder), forwarderAt);
        assertEq(hub.admin(), admin);
        script.run(); // Changes nothing.

        token.registerChainAfterDelay(10, ChainTypes.EVM);
        vm.setEnv("REMOTE_CHAIN_ID", "10");
        vm.setEnv("REMOTE_BRIDGE", vm.toString(bytes32(uint256(0xb))));
        vm.setEnv("REMOTE_TOKEN", vm.toString(bytes32(uint256(0xc))));
        vm.setEnv("REMOTE_SUPPLY", "100");
        vm.setEnv("DAILY_LIMIT", "5");
        vm.setEnv("VALIDATORS_A", string.concat(vm.toString(address(1)), ",", vm.toString(address(2))));
        vm.setEnv("VALIDATORS_B", vm.toString(address(3)));
        vm.setEnv("QUORUM_A", "2");
        vm.setEnv("QUORUM_B", "1");
        (bytes memory proposal, bytes memory activation) = script.route();
        vm.prank(admin);
        (bool proposed,) = hubAt.call(proposal);
        assertTrue(proposed);
        vm.warp(block.timestamp + 2 days);
        vm.prank(address(0xBEEF));
        (bool activated,) = hubAt.call(activation);
        assertTrue(activated);
        assertEq(hub.getChain(10).supply, 100e6);
        assertEq(hub.getChain(10).dailyLimit, 5e6);
        assertEq(hub.getRoute(hub.routeIdOf(10, bytes32(uint256(0xb)))).quorumA, 2);
    }
}
