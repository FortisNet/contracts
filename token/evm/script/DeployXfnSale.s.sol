// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Script, console} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {XfnSale} from "../src/XfnSale.sol";

/// @title XfnSale deployment
/// @notice Deploys one fixed-price sale on the chain the RPC points at. Each chain gets its own
///         sale with its own price (BNB and ETH are worth different amounts).
///
/// Settings (environment):
///   XFN_TOKEN              the XFN contract on this chain
///   XFN_SALE_PER_NATIVE    whole XFN per whole native coin, e.g. 100000 on BNB Chain
///   XFN_SALE_TREASURY      where payments are forwarded (prefer a Safe)
///   XFN_SALE_OWNER         who can pause the sale and withdraw unsold XFN (defaults to XFN_ADMIN)
///
/// The sale sells nothing until XFN is transferred into it: after deploying, the owner sends the
/// amount for sale to the printed address with a plain `transfer`.
contract DeployXfnSale is Script {
    error SettingRequired(string name);
    error NotXfn(address token);

    function run() external returns (XfnSale sale) {
        address token = vm.envAddress("XFN_TOKEN");
        uint256 perNative = vm.envUint("XFN_SALE_PER_NATIVE");
        address treasury = vm.envAddress("XFN_SALE_TREASURY");
        address owner = vm.envOr("XFN_SALE_OWNER", vm.envOr("XFN_ADMIN", address(0)));
        if (perNative == 0) revert SettingRequired("XFN_SALE_PER_NATIVE");
        if (owner == address(0)) revert SettingRequired("XFN_SALE_OWNER");
        if (token.code.length == 0) revert NotXfn(token);

        uint8 decimals = IERC20Metadata(token).decimals();
        uint256 xfnPerNative = perNative * 10 ** decimals;

        vm.startBroadcast();
        sale = new XfnSale(IERC20(token), xfnPerNative, payable(treasury), owner);
        vm.stopBroadcast();

        console.log("XfnSale", address(sale));
        console.log("  chain id       ", block.chainid);
        console.log("  token          ", token);
        console.log("  XFN per coin   ", perNative);
        console.log("  treasury       ", treasury);
        console.log("  owner          ", owner);
        console.log("Next: transfer the XFN for sale to the sale address.");
    }
}
