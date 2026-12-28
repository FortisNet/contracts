// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FortisNetTokenController} from "../../src/FortisNetTokenController.sol";

/// @dev Stand-in for a bridge: holds the minter role and escrows XFN, with no attestation checks.
contract BridgeHarness {
    FortisNetTokenController public immutable CONTROLLER;

    constructor(FortisNetTokenController controller) {
        CONTROLLER = controller;
    }

    function mint(bytes32 id, uint64 chainId, bytes32 burnRef, address to, uint128 gross, uint128 minimum) external {
        CONTROLLER.mintForBridge(id, chainId, burnRef, 0, to, gross, minimum);
    }

    function approve(uint256 amount) external {
        IERC20(CONTROLLER.token()).approve(address(CONTROLLER), amount);
    }

    function burn(bytes32 id, uint64 chainId, uint128 amount) external {
        CONTROLLER.burnForBridge(id, chainId, amount);
    }

    function claimExempt(uint256 amount) external {
        CONTROLLER.claimExempt(amount);
    }

    function transferExempt(address to, uint256 amount) external {
        CONTROLLER.transferExempt(to, amount);
    }

    /// @dev HIP-719: associate this contract with the token.
    function associate() external {
        (bool ok,) = CONTROLLER.token().call(abi.encodeWithSignature("associate()"));
        require(ok, "associate");
    }
}
