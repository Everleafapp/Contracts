// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IVault} from "infinity-core/src/interfaces/IVault.sol";
import {ICLPoolManager} from "infinity-core/src/pool-cl/interfaces/ICLPoolManager.sol";
import {LeafStakePool} from "../src/funded/LeafStakePool.sol";
import {LeafChallengeRegistry} from "../src/funded/LeafChallengeRegistry.sol";
import {LeafFundedAccountFactory} from "../src/funded/LeafFundedAccountFactory.sol";
import {LeafPoolTwapOracle} from "../src/oracle/LeafPoolTwapOracle.sol";
import {LeafV4SpotReader, LeafInfinitySpotReader} from "../src/oracle/LeafSpotReaders.sol";
import {LeafV4SwapAdapter} from "../src/adapters/LeafV4SwapAdapter.sol";
import {LeafInfinitySwapAdapter} from "../src/adapters/LeafInfinitySwapAdapter.sol";
import {LeafLpLocker} from "../src/pools/LeafLpLocker.sol";

/// @title DeployFunded
/// @notice Deploys the Funded Agents stack and the LP locker on one chain, with FUNDED_LIVE off and no caps (nothing
///         can open until the admin sets caps, adds tiers, lists tokens and turns it on). NOT run by us on any live
///         network; see DEPLOY.md.
///         forge script script/DeployFunded.s.sol --rpc-url bsc --broadcast --private-key $DEPLOYER_KEY
///         Env: ADMIN, TREASURY, ATTESTER, BASE (wrapped native or a stablecoin), FEE_TOKEN (0x0 = native),
///         STAKE_TOKEN (a stand-in until LEAF exists), DEX ("v4" or "infinity"), POOL_MANAGER (v4) or VAULT +
///         CL_POOL_MANAGER (infinity), WRAPPED_NATIVE.
contract DeployFunded is Script {
    struct Params {
        address deployer;
        address admin;
        address treasury;
        address attester;
        address base;
        address feeToken;
        address stakeToken;
        bool infinity;
        address poolManager; // v4 PoolManager, or Infinity CLPoolManager
        address vault; // Infinity only
        address wrappedNative;
    }

    struct Deployed {
        address stakePool;
        address challenges;
        address factory;
        address stakeOracle; // 7-day TWAP for stake
        address tradeOracle; // shorter TWAP for account valuation
        address spotReader;
        address adapter;
        address locker;
    }

    function run() external returns (Deployed memory d) {
        bool inf = keccak256(bytes(vm.envOr("DEX", string("v4")))) == keccak256("infinity");
        Params memory p = Params({
            deployer: msg.sender,
            admin: vm.envAddress("ADMIN"),
            treasury: vm.envAddress("TREASURY"),
            attester: vm.envAddress("ATTESTER"),
            base: vm.envAddress("BASE"),
            feeToken: vm.envOr("FEE_TOKEN", address(0)),
            stakeToken: vm.envAddress("STAKE_TOKEN"),
            infinity: inf,
            poolManager: inf ? vm.envAddress("CL_POOL_MANAGER") : vm.envAddress("POOL_MANAGER"),
            vault: inf ? vm.envAddress("VAULT") : address(0),
            wrappedNative: vm.envAddress("WRAPPED_NATIVE")
        });
        d = deploy(p);
        console.log("StakePool       ", d.stakePool);
        console.log("Challenges      ", d.challenges);
        console.log("Factory         ", d.factory);
        console.log("StakeOracle     ", d.stakeOracle);
        console.log("TradeOracle     ", d.tradeOracle);
        console.log("Adapter         ", d.adapter);
        console.log("Locker          ", d.locker);
    }

    /// @dev The deployer configures what must be wired, then hands every contract to the admin (two-step: the admin
    ///      calls acceptOwnership on each).
    function deploy(Params memory p) public returns (Deployed memory d) {
        vm.startBroadcast(p.deployer);
        LeafStakePool sp = new LeafStakePool(p.deployer, p.treasury);
        LeafChallengeRegistry reg = new LeafChallengeRegistry(p.deployer, p.attester, p.treasury, p.feeToken);
        LeafPoolTwapOracle stakeOracle = new LeafPoolTwapOracle(p.admin);
        LeafPoolTwapOracle tradeOracle = new LeafPoolTwapOracle(p.admin);
        LeafFundedAccountFactory f = new LeafFundedAccountFactory(
            p.deployer, p.base, address(reg), address(sp), address(tradeOracle), p.treasury, p.attester
        );
        if (p.infinity) {
            d.spotReader = address(new LeafInfinitySpotReader(p.poolManager));
            d.adapter = address(new LeafInfinitySwapAdapter(IVault(p.vault), ICLPoolManager(p.poolManager), p.wrappedNative));
        } else {
            d.spotReader = address(new LeafV4SpotReader(IPoolManager(p.poolManager)));
            d.adapter = address(new LeafV4SwapAdapter(IPoolManager(p.poolManager), p.wrappedNative));
        }
        d.locker = address(new LeafLpLocker(p.admin, p.treasury));

        sp.setStakeToken(p.stakeToken, false);
        sp.setPriceSource(address(stakeOracle));
        sp.setRegistry(address(f));
        reg.setFactory(address(f));
        f.setAdapter(d.adapter, true);
        // FUNDED_LIVE stays false; caps stay 0.
        sp.transferOwnership(p.admin);
        reg.transferOwnership(p.admin);
        f.transferOwnership(p.admin);
        vm.stopBroadcast();

        d.stakePool = address(sp);
        d.challenges = address(reg);
        d.factory = address(f);
        d.stakeOracle = address(stakeOracle);
        d.tradeOracle = address(tradeOracle);
    }
}
