// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Test} from "forge-std/Test.sol";
import {DeployFortisNetToken} from "../script/DeployFortisNetToken.s.sol";
import {FortisNetToken} from "../src/FortisNetToken.sol";

/// @dev Stands in for the canonical CREATE2 proxy so the test exercises the same address arithmetic
///      the script relies on, without depending on a fork.
contract LocalCreate2Factory {
    function deploy(bytes32 salt, address admin, uint256 initialSupply) external returns (address) {
        return address(new FortisNetToken{salt: salt}(admin, initialSupply));
    }
}

contract DeployFortisNetTokenTest is Test {
    DeployFortisNetToken internal deployer;
    LocalCreate2Factory internal factory;

    /// @dev `DeployInterledgerHub.t.sol` sets `XFN_ADMIN` to the same address, because tests share their settings.
    address internal admin = makeAddr("adminSafe");

    function setUp() public {
        deployer = new DeployFortisNetToken();
        factory = new LocalCreate2Factory();
    }

    function _config() internal view returns (DeployFortisNetToken.Config memory cfg) {
        cfg.salt = keccak256("XFN v1");
        cfg.admin = admin;
        cfg.initialSupply = 2_000_000_000 * 10 ** 6;
    }

    /// The property the whole script exists for.
    function testAddressIsIdenticalAcrossChains() public {
        DeployFortisNetToken.Config memory cfg = _config();

        vm.chainId(1);
        address onEthereum = deployer.computeAddress(address(factory), cfg);
        bytes32 hashOnEthereum = keccak256(deployer.initCode(cfg));

        vm.chainId(8453);
        address onBase = deployer.computeAddress(address(factory), cfg);

        vm.chainId(42161);
        address onArbitrum = deployer.computeAddress(address(factory), cfg);

        assertEq(onEthereum, onBase, "Base address diverged");
        assertEq(onEthereum, onArbitrum, "Arbitrum address diverged");
        assertEq(keccak256(deployer.initCode(cfg)), hashOnEthereum, "init code is not chain independent");
    }

    /// And the prediction has to match what actually gets deployed, on more than one chain.
    function testPredictedAddressMatchesTheRealDeploymentOnEveryChain() public {
        DeployFortisNetToken.Config memory cfg = _config();
        address predicted = deployer.computeAddress(address(factory), cfg);

        // Two chains are two separate states, so snapshot between them: CREATE2 refuses a repeat
        // deployment to an occupied address, which is the whole reason the salt must be reused
        // rather than varied.
        uint256 clean = vm.snapshotState();

        vm.chainId(1);
        address deployedOnEth = factory.deploy(cfg.salt, cfg.admin, cfg.initialSupply);
        assertEq(deployedOnEth, predicted);
        assertEq(FortisNetToken(deployedOnEth).symbol(), "XFN");
        assertEq(FortisNetToken(deployedOnEth).defaultAdmin(), admin);
        assertEq(FortisNetToken(deployedOnEth).balanceOf(admin), cfg.initialSupply, "genesis supply goes to admin");

        vm.revertToState(clean);

        vm.chainId(8453);
        address deployedOnBase = factory.deploy(cfg.salt, cfg.admin, cfg.initialSupply);
        assertEq(deployedOnBase, predicted, "the two chains disagree");
        assertEq(deployedOnBase, deployedOnEth, "same salt and code must give the same address");
    }

    function testDifferentAdminSaltOrInitialSupplyChangesTheAddress() public {
        DeployFortisNetToken.Config memory base = _config();
        address baseline = deployer.computeAddress(address(factory), base);

        DeployFortisNetToken.Config memory otherAdmin = base;
        otherAdmin.admin = makeAddr("otherSafe");
        assertTrue(deployer.computeAddress(address(factory), otherAdmin) != baseline, "admin must bind");

        DeployFortisNetToken.Config memory otherSalt = base;
        otherSalt.salt = keccak256("XFN v2");
        assertTrue(deployer.computeAddress(address(factory), otherSalt) != baseline, "salt must bind");

        // A zero-supply chain lands on a different address from the genesis chain.
        DeployFortisNetToken.Config memory zeroSupply = base;
        zeroSupply.initialSupply = 0;
        assertTrue(deployer.computeAddress(address(factory), zeroSupply) != baseline, "initial supply must bind");
    }

    function testConfigReadsWholeTokensAndRejectsAmountsAboveTheCap() public {
        vm.setEnv("XFN_SALT", "XFN v1");
        vm.setEnv("XFN_ADMIN", vm.toString(admin));
        vm.setEnv("XFN_INITIAL_SUPPLY", "2000000000");
        assertEq(deployer.config().initialSupply, 2_000_000_000 * 10 ** 6);

        vm.setEnv("XFN_INITIAL_SUPPLY", "0");
        assertEq(deployer.config().initialSupply, 0);

        vm.setEnv("XFN_INITIAL_SUPPLY", "2000000001");
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployFortisNetToken.InitialSupplyAboveCap.selector,
                uint256(2_000_000_001),
                uint256(2_000_000_000 * 10 ** 6)
            )
        );
        deployer.config();
    }

    /// Redeploying the same configuration must not be possible by accident.
    function testRedeployingTheSameSaltReverts() public {
        DeployFortisNetToken.Config memory cfg = _config();
        factory.deploy(cfg.salt, cfg.admin, cfg.initialSupply);

        vm.expectRevert();
        factory.deploy(cfg.salt, cfg.admin, cfg.initialSupply);
    }

    /// The canonical factory is what the script uses by default.
    function testDefaultOverloadUsesTheCanonicalFactory() public view {
        DeployFortisNetToken.Config memory cfg = _config();
        assertEq(deployer.computeAddress(cfg), deployer.computeAddress(0x4e59b44847b379578588920cA78FbF26c0B4956C, cfg));
    }
}
