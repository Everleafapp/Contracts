// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {Dex, IDexManager} from "@dex/Dex.sol";
import {LeafDeploy} from "./lib/LeafDeploy.sol";
import {LeafFactory} from "../src/LeafFactory.sol";

/// @title Deploy
/// @notice Deploys Leaf on one chain. Every address and target comes from the environment; nothing is hardcoded.
///         A DRY RUN BY DEFAULT: without `LEAF_BROADCAST=true` the script only simulates (it never opens a
///         broadcast, so `--broadcast` on the command line has nothing to send), logs what it would deploy, and writes
///         no file. To go live both are needed: `LEAF_BROADCAST=true` and `--broadcast`, and
///         `LEAF_CONFIRM_CHAIN` must repeat the chain id.
///
///         Build and chain must match: `forge script` (Uniswap v4) for Elysium 99901, Robinhood Chain 4663, HyperEVM 999, Base 8453, Arc
///         5042, Ethereum 1, Arbitrum One 42161, Avalanche C-Chain 43114 and the testnets 46630, 998; `FOUNDRY_PROFILE=infinity forge script` (PancakeSwap Infinity) for BNB Chain 56 and
///         its testnet 97. HyperEVM deploys need big blocks, which need a HyperCore account for the deployer.
///
///         A live run on a mainnet refuses `DEPLOYER_PK`: sign with `--ledger` or `--account`, with `--sender` equal to
///         `LEAF_DEPLOYER`.
///
///         Environment (all required unless marked):
///           LEAF_DEPLOYER          the address that deploys (its next six nonces are used)
///           LEAF_POOL_MANAGER      Uniswap v4 PoolManager, or Infinity CLPoolManager
///           LEAF_PERMIT2           the DEX's Permit2
///           LEAF_ADMIN             factory admin
///           LEAF_PLATFORM_WALLET   platform wallet (the same address on every chain)
///           LEAF_HOT_WALLET        hot wallet: 20% of every tier (the same address on every chain)
///           LEAF_ATTESTER          optional, links accounts to wallets in the escrow (default LEAF_DISTRIBUTOR)
///           LEAF_CREATOR_MANAGER   proposes takeovers
///           LEAF_DISTRIBUTOR       the ops bot: pays out, credits and spends the pots
///           LEAF_TARGET_FLOOR, LEAF_TARGET_CEILING        immutable native target bounds, wei
///           LEAF_TARGET_MIN, LEAF_TARGET_DEFAULT, LEAF_TARGET_MAX   the first target range, wei
///           LEAF_REASSIGN_NOTICE   optional, seconds, default 24 hours
///           LEAF_LINK_DELAY        optional, seconds a new account link waits before it can claim, default 24 hours
///           LEAF_BRIDGE_TARGET     optional, a first bridge call Crosschain pots may be released into (default none)
///           LEAF_BRIDGE_SELECTOR   with LEAF_BRIDGE_TARGET: its function selector (bytes4)
///           LEAF_BRIDGE_DATA_LENGTH with LEAF_BRIDGE_TARGET: that call's exact calldata length in bytes
///           LEAF_LAUNCH_FEE        optional, wei, default 0
///           LEAF_ALLOW_UNLISTED    optional, default false (testnets only: quotes the admin has not listed)
///           LEAF_DEPLOYMENT_FILE   optional, where the live run writes its addresses (default deployments/<chainId>.json)
///           LEAF_PREDICT_FILE      optional, a dry run writes the addresses it would deploy there
contract Deploy is Script {
    error WrongBuildForChain(uint256 chainId, string build);
    error ConfirmChain(uint256 chainId);
    error KeyFileOnMainnet();

    function run() external returns (LeafDeploy.System memory s) {
        _checkBuild();
        bool live = vm.envOr("LEAF_BROADCAST", false);
        address deployer = vm.envAddress("LEAF_DEPLOYER");
        LeafDeploy.Params memory p = params();

        if (live) {
            if (vm.envOr("LEAF_CONFIRM_CHAIN", uint256(0)) != block.chainid) revert ConfirmChain(block.chainid);
            if (_isMainnet() && vm.envOr("DEPLOYER_PK", uint256(0)) != 0) revert KeyFileOnMainnet();
            uint256 key = vm.envOr("DEPLOYER_PK", uint256(0));
            if (key != 0) vm.startBroadcast(key);
            else vm.startBroadcast(deployer);
        } else {
            vm.startPrank(deployer);
        }
        s = LeafDeploy.deploy(p, deployer);
        if (live) {
            vm.stopBroadcast();
            _write(s);
        } else {
            vm.stopPrank();
            // A dry run can write what it would deploy, so the deploy script can compare it with expected.json.
            string memory predict = vm.envOr("LEAF_PREDICT_FILE", string(""));
            if (bytes(predict).length != 0) _writeTo(s, predict);
        }

        console2.log(live ? "LIVE deploy" : "DRY RUN: nothing was sent", Dex.NAME, block.chainid);
        console2.log("LeafRouter", address(s.router));
        console2.log("LeafFeeVault", address(s.feeVault));
        console2.log("LeafEscrow", address(s.escrow));
        console2.log("LeafTokenDeployer", address(s.tokenDeployer));
        console2.log("LeafToken implementation", address(s.tokenDeployer.implementation()));
        console2.log("LeafLocker", address(s.locker));
        console2.log("LeafHook", address(s.hook));
        console2.log("LeafFactory", address(s.factory));
    }

    /// @notice The deploy parameters, from the environment.
    function params() public view returns (LeafDeploy.Params memory p) {
        p.poolManager = IDexManager(vm.envAddress("LEAF_POOL_MANAGER"));
        p.permit2 = vm.envAddress("LEAF_PERMIT2");
        p.admin = vm.envAddress("LEAF_ADMIN");
        p.platform = vm.envAddress("LEAF_PLATFORM_WALLET");
        p.creatorManager = vm.envAddress("LEAF_CREATOR_MANAGER");
        p.distributor = vm.envAddress("LEAF_DISTRIBUTOR");
        p.hot = vm.envAddress("LEAF_HOT_WALLET");
        p.attester = vm.envOr("LEAF_ATTESTER", p.distributor);
        p.reassignNotice = vm.envOr("LEAF_REASSIGN_NOTICE", uint256(24 hours));
        p.linkDelay = vm.envOr("LEAF_LINK_DELAY", uint256(24 hours));
        p.bridgeTarget = vm.envOr("LEAF_BRIDGE_TARGET", address(0));
        if (p.bridgeTarget != address(0)) {
            p.bridgeSelector = bytes4(vm.envBytes("LEAF_BRIDGE_SELECTOR"));
            p.bridgeDataLength = vm.envUint("LEAF_BRIDGE_DATA_LENGTH");
        }
        p.targetFloor = vm.envUint("LEAF_TARGET_FLOOR");
        p.targetCeiling = vm.envUint("LEAF_TARGET_CEILING");
        p.config = LeafDeploy.config(
            vm.envUint("LEAF_TARGET_MIN"), vm.envUint("LEAF_TARGET_DEFAULT"), vm.envUint("LEAF_TARGET_MAX")
        );
        p.config.launchFee = uint96(vm.envOr("LEAF_LAUNCH_FEE", uint256(0)));
        p.config.unlistedQuotesAllowed = vm.envOr("LEAF_ALLOW_UNLISTED", false);
    }

    /// @notice Where the live run writes its addresses: `LEAF_DEPLOYMENT_FILE`, or deployments/<chainId>.json. A rehearsal on
    ///         a local fork sets it to deployments/rehearsal/<chainId>.json so the real record is never overwritten.
    function deploymentFile() public view returns (string memory) {
        return vm.envOr("LEAF_DEPLOYMENT_FILE", string.concat("deployments/", vm.toString(block.chainid), ".json"));
    }

    function _isMainnet() internal view returns (bool) {
        return block.chainid == 99901 || block.chainid == 4663 || block.chainid == 999 || block.chainid == 56
            || block.chainid == 8453 || block.chainid == 5042 || block.chainid == 1 || block.chainid == 42161
            || block.chainid == 43114 || block.chainid == 143 || block.chainid == 196 || block.chainid == 988
            || block.chainid == 4326;
    }

    /// @dev A v4 build on BNB Chain, or an Infinity build on the other chains, would deploy against the wrong manager.
    function _checkBuild() internal view {
        bool infinityChain = block.chainid == 56 || block.chainid == 97;
        bool v4Chain =
            block.chainid == 99901 || block.chainid == 4663 || block.chainid == 46630 || block.chainid == 999
                || block.chainid == 998
                || block.chainid == 8453 || block.chainid == 5042 || block.chainid == 1 || block.chainid == 42161
                || block.chainid == 43114 || block.chainid == 143 || block.chainid == 196 || block.chainid == 988
                || block.chainid == 4326;
        bool infinityBuild = keccak256(bytes(Dex.NAME)) == keccak256("pancakeswap-infinity");
        if ((infinityChain && !infinityBuild) || (v4Chain && infinityBuild)) {
            revert WrongBuildForChain(block.chainid, Dex.NAME);
        }
    }

    function _write(LeafDeploy.System memory s) internal {
        _writeTo(s, deploymentFile());
    }

    function _writeTo(LeafDeploy.System memory s, string memory file) internal {
        string memory o = "deployment";
        vm.serializeString(o, "dex", Dex.NAME);
        vm.serializeUint(o, "chainId", block.chainid);
        vm.serializeAddress(o, "router", address(s.router));
        vm.serializeAddress(o, "feeVault", address(s.feeVault));
        vm.serializeAddress(o, "escrow", address(s.escrow));
        vm.serializeAddress(o, "tokenDeployer", address(s.tokenDeployer));
        vm.serializeAddress(o, "tokenImplementation", address(s.tokenDeployer.implementation()));
        vm.serializeAddress(o, "locker", address(s.locker));
        vm.serializeAddress(o, "hook", address(s.hook));
        string memory json = vm.serializeAddress(o, "factory", address(s.factory));
        vm.writeJson(json, file);
    }
}
