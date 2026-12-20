// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {WalletRegistry} from "../src/WalletRegistry.sol";

/// @dev Proves the CREATE2 address depends only on (deployer, salt, bytecode)
///      and NOT on the chain — the guarantee behind "same address on ETH & BNB".
contract DeterministicAddressTest is Test {
    bytes32 internal constant SALT =
        keccak256(bytes("fortisnet.io/WalletRegistry/test"));

    function _deploy(bytes32 salt) internal returns (address) {
        return address(new WalletRegistry{salt: salt}());
    }

    function test_SameAddressAcrossChainIds() public {
        // Deploy on "Ethereum", roll back all state, then deploy on "BNB Chain"
        // from the same deployer + salt. Same address proves chain-independence.
        uint256 snap = vm.snapshotState();

        vm.chainId(1);
        address onEth = _deploy(SALT);
        // The per-chain domain separator still tracks the live chainId.
        assertEq(WalletRegistry(onEth).domainSeparatorEIP712(), _sep(onEth, 1));

        vm.revertToState(snap);

        vm.chainId(56);
        address onBnb = _deploy(SALT);
        assertEq(WalletRegistry(onBnb).domainSeparatorEIP712(), _sep(onBnb, 56));

        assertEq(onEth, onBnb, "CREATE2 address must be identical across chains");
    }

    function test_DifferentSaltDifferentAddress() public {
        uint256 snap = vm.snapshotState();
        address a = _deploy(bytes32(uint256(1)));
        vm.revertToState(snap);
        address b = _deploy(bytes32(uint256(2)));
        assertTrue(a != b, "different salt must yield a different address");
    }

    function _sep(address reg, uint256 chainId) internal pure returns (bytes32) {
        return
            keccak256(
                abi.encode(
                    keccak256(
                        "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"
                    ),
                    keccak256(bytes("FortisWalletRegistry")),
                    keccak256(bytes("3")),
                    chainId,
                    reg
                )
            );
    }
}
