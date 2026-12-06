// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {InfinitySeeding, ICLPositionManager} from "./lib/InfinitySeeding.sol";

/// @title SeedPoolInfinity
/// @notice Seeds the LEAF/BNB (or LEAF/USDT, LEAF/USDC) full-range pool on PancakeSwap Infinity CL and mints the LP
///         NFT to the locker. NOT run by us on any live network; see DEPLOY.md.
///         forge script script/SeedPoolInfinity.s.sol --rpc-url bsc --broadcast --private-key $TREASURY_KEY
///         Env: CL_POSITION_MANAGER (default BNB Chain mainnet), PERMIT2 (default BNB Chain), LEAF, QUOTE (0x0 = BNB),
///         QUOTE_DECIMALS (18), FEE (2500), TICK_SPACING (50), LEAF_PRICE_E18, LEAF_AMOUNT, QUOTE_AMOUNT, LOCKER,
///         MAX_TICK_DRIFT (50).
contract SeedPoolInfinity is Script {
    function run() external returns (uint256 tokenId, uint128 liquidity) {
        InfinitySeeding.Params memory p = InfinitySeeding.Params({
            positionManager: ICLPositionManager(
                vm.envOr("CL_POSITION_MANAGER", address(0x55f4c8abA71A1e923edC303eb4fEfF14608cC226))
            ),
            permit2: vm.envOr("PERMIT2", address(0x31c2F6fcFf4F8759b3Bd5Bf0e1084A055615c768)),
            leaf: vm.envAddress("LEAF"),
            quote: vm.envOr("QUOTE", address(0)),
            quoteDecimals: uint8(vm.envOr("QUOTE_DECIMALS", uint256(18))),
            fee: uint24(vm.envOr("FEE", uint256(2500))),
            tickSpacing: int24(int256(vm.envOr("TICK_SPACING", uint256(50)))),
            leafPriceE18: vm.envUint("LEAF_PRICE_E18"),
            leafAmount: vm.envUint("LEAF_AMOUNT"),
            quoteAmount: vm.envUint("QUOTE_AMOUNT"),
            lpOwner: vm.envAddress("LOCKER"),
            refundTo: msg.sender,
            maxTickDrift: int24(int256(vm.envOr("MAX_TICK_DRIFT", uint256(50))))
        });
        vm.startBroadcast();
        (tokenId, liquidity,) = InfinitySeeding.seed(p);
        vm.stopBroadcast();
        console.log("LP NFT id", tokenId);
        console.log("liquidity", uint256(liquidity));
    }
}
