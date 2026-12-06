// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script} from "forge-std/Script.sol";
import {NttManager} from "ntt/NttManager/NttManager.sol";
import {WormholeTransceiver} from "ntt/Transceiver/WormholeTransceiver/WormholeTransceiver.sol";

/// @title RegisterHub
/// @notice The spoke owner registers the Solana hub (or changes its inbound limit) after the hub exists.
///         NOT run by us on any live network; see DEPLOY.md.
///         forge script script/RegisterHub.s.sol --rpc-url base --broadcast --private-key $OWNER_KEY
///         Env: MANAGER, TRANSCEIVER, HUB_MANAGER (bytes32: Solana program id), HUB_TRANSCEIVER (bytes32: emitter),
///         INBOUND_LIMIT_LEAF, HUB_CHAIN (1), HUB_DECIMALS (6).
contract RegisterHub is Script {
    function run() external {
        NttManager m = NttManager(vm.envAddress("MANAGER"));
        WormholeTransceiver t = WormholeTransceiver(vm.envAddress("TRANSCEIVER"));
        uint16 hubChain = uint16(vm.envOr("HUB_CHAIN", uint256(1)));
        vm.startBroadcast();
        m.setPeer(
            hubChain,
            vm.envBytes32("HUB_MANAGER"),
            uint8(vm.envOr("HUB_DECIMALS", uint256(6))),
            vm.envUint("INBOUND_LIMIT_LEAF") * 1e18
        );
        t.setWormholePeer(hubChain, vm.envBytes32("HUB_TRANSCEIVER"));
        vm.stopBroadcast();
    }
}
