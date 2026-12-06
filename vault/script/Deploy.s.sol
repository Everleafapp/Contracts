// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {LeafVaultFactory} from "../src/LeafVaultFactory.sol";

/// @notice Deploys LeafVaultFactory (and, inside its constructor, the LeafVault implementation) through the standard
///         CREATE2 deployer, so the factory has the same address on every chain for the same build. Idempotent: if the
///         factory is already there it only records it.
///
///         The signer comes from the command line (--account, --ledger, --private-key or --unlocked); this script
///         never reads a key. Output (broadcast only): deployments/<chainId>.json, or the path in DEPLOY_OUT.
///
///         Dry run (no broadcast): forge script script/Deploy.s.sol --rpc-url elysium
contract Deploy is Script {
    bytes32 public constant SALT = keccak256("everleaf/leafvault/factory/v1");

    function expected() public pure returns (address) {
        return vm.computeCreate2Address(SALT, keccak256(type(LeafVaultFactory).creationCode), CREATE2_FACTORY);
    }

    function run() external returns (LeafVaultFactory factory) {
        require(CREATE2_FACTORY.code.length != 0, "no CREATE2 deployer on this chain");
        address want = expected();
        bool fresh = want.code.length == 0;
        if (fresh) {
            vm.startBroadcast();
            factory = new LeafVaultFactory{salt: SALT}();
            vm.stopBroadcast();
            require(address(factory) == want, "factory address mismatch");
        } else {
            factory = LeafVaultFactory(want);
        }
        address impl = factory.implementation();
        console2.log("chain", block.chainid);
        console2.log("factory", address(factory), fresh ? "(deployed now)" : "(already deployed)");
        console2.log("implementation", impl);

        // Only a real broadcast writes the record; a dry run just prints.
        if (!vm.isContext(VmSafe.ForgeContext.ScriptBroadcast) && !vm.isContext(VmSafe.ForgeContext.ScriptResume)) {
            return factory;
        }
        string memory k = "deploy";
        vm.serializeUint(k, "chainId", block.chainid);
        vm.serializeAddress(k, "factory", address(factory));
        vm.serializeAddress(k, "implementation", impl);
        vm.serializeBytes32(k, "create2Salt", SALT);
        vm.serializeBytes32(k, "factoryCodeHash", address(factory).codehash);
        vm.serializeBytes32(k, "implementationCodeHash", impl.codehash);
        string memory json = vm.serializeUint(k, "block", block.number);
        string memory out = vm.envOr("DEPLOY_OUT", string.concat("deployments/", vm.toString(block.chainid), ".json"));
        vm.writeJson(json, out);
    }
}
