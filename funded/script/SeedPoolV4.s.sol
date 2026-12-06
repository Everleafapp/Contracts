// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {V4Seeding, IV4PositionManager} from "./lib/V4Seeding.sol";

/// @title SeedPoolV4
/// @notice Seeds the LEAF/native (or LEAF/USDC) full-range pool on a Uniswap v4 chain from the treasury key and
///         mints the LP NFT straight to the locker. NOT run by us on any live network; see DEPLOY.md.
///         forge script script/SeedPoolV4.s.sol --rpc-url base --broadcast --private-key $TREASURY_KEY
///         Env: POSITION_MANAGER, PERMIT2 (default canonical), LEAF, QUOTE (0x0 = native), QUOTE_DECIMALS (18),
///         FEE (3000), TICK_SPACING (60), LEAF_PRICE_E18, LEAF_AMOUNT, QUOTE_AMOUNT, LOCKER, MAX_TICK_DRIFT (60).
contract SeedPoolV4 is Script {
    function run() external returns (uint256 tokenId, uint128 liquidity) {
        V4Seeding.Params memory p = V4Seeding.Params({
            positionManager: IV4PositionManager(vm.envAddress("POSITION_MANAGER")),
            permit2: vm.envOr("PERMIT2", address(0x000000000022D473030F116dDEE9F6B43aC78BA3)),
            leaf: vm.envAddress("LEAF"),
            quote: vm.envOr("QUOTE", address(0)),
            quoteDecimals: uint8(vm.envOr("QUOTE_DECIMALS", uint256(18))),
            fee: uint24(vm.envOr("FEE", uint256(3000))),
            tickSpacing: int24(int256(vm.envOr("TICK_SPACING", uint256(60)))),
            leafPriceE18: vm.envUint("LEAF_PRICE_E18"),
            leafAmount: vm.envUint("LEAF_AMOUNT"),
            quoteAmount: vm.envUint("QUOTE_AMOUNT"),
            lpOwner: vm.envAddress("LOCKER"),
            refundTo: msg.sender,
            maxTickDrift: int24(int256(vm.envOr("MAX_TICK_DRIFT", uint256(60))))
        });
        vm.startBroadcast();
        (tokenId, liquidity,) = V4Seeding.seed(p);
        vm.stopBroadcast();
        console.log("LP NFT id", tokenId);
        console.log("liquidity", uint256(liquidity));
    }
}
