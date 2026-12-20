// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Vm} from "forge-std/Vm.sol";
import {FortisNetToken} from "../../src/FortisNetToken.sol";

/// @dev Test shortcuts for the two delayed configuration steps. Each one proposes, waits out
///      `CONFIG_DELAY` and activates, exactly as governance would over two days. A `vm.prank` placed
///      before a call reaches the proposal, which is the only administrator-gated step; activation is
///      open to anyone. Tests of the delay itself call the propose and activate functions directly.
library TokenConfig {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    function appointBridgeMinter(FortisNetToken token, address minter) internal {
        token.proposeBridgeMinter(minter);
        VM.warp(block.timestamp + token.CONFIG_DELAY());
        token.activateBridgeMinter();
    }

    function raiseMaxBridgeMintAmount(FortisNetToken token, uint256 newLimit) internal {
        token.proposeMaxBridgeMintAmount(newLimit);
        VM.warp(block.timestamp + token.CONFIG_DELAY());
        token.activateMaxBridgeMintAmount();
    }

    function registerChainAfterDelay(FortisNetToken token, uint64 chainId, uint8 chainType) internal {
        token.proposeChain(chainId, chainType);
        VM.warp(block.timestamp + token.CONFIG_DELAY());
        token.activateChain(chainId);
    }
}
