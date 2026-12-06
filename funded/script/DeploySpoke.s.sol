// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {NttManager} from "ntt/NttManager/NttManager.sol";
import {IManagerBase} from "ntt/interfaces/IManagerBase.sol";
import {WormholeTransceiver} from "ntt/Transceiver/WormholeTransceiver/WormholeTransceiver.sol";
import {LeafMirror} from "../src/LeafMirror.sol";

/// @title DeploySpoke
/// @notice Deploys one LEAF spoke on an EVM chain: LeafMirror + NttManager (BURNING mode, behind an ERC1967 proxy) +
///         WormholeTransceiver (proxy), wires them, sets the outbound rate limit and, if given, registers the Solana
///         hub as the peer. The token's minter is the manager proxy, predicted from the deployer's nonce before
///         anything is deployed and checked after.
/// @dev    Run (NOT run by us on any live network; see DEPLOY.md):
///         forge script script/DeploySpoke.s.sol --rpc-url base --broadcast --private-key $DEPLOYER_KEY
///         (after script/build-ntt.sh). Env: WORMHOLE_CORE, OUTBOUND_LIMIT_LEAF, INBOUND_LIMIT_LEAF, OWNER, optional HUB_MANAGER (bytes32),
///         HUB_TRANSCEIVER (bytes32: the Solana program's emitter account), HUB_CHAIN (default 1 = Solana),
///         HUB_DECIMALS (default 6 = pump.fun), CONSISTENCY_LEVEL (default 1 = finalized on most EVM chains).
contract DeploySpoke is Script {
    struct Params {
        address deployer; // the broadcasting key's address
        address wormholeCore; // the chain's Wormhole core bridge
        uint16 wormholeChainId; // the chain's Wormhole chain id (read from the core bridge when 0)
        uint8 consistencyLevel;
        uint64 rateLimitDuration; // seconds; 1 day
        uint256 outboundLimit; // LEAF wei per rate-limit window
        uint256 inboundLimit; // LEAF wei per window, from the hub
        address owner; // gets manager (and with it transceiver) ownership and the pauser role at the end
        uint16 hubChain; // Wormhole chain id of the hub (1 = Solana)
        bytes32 hubManager; // the hub's NTT manager (Solana: the program id); 0 = register later
        bytes32 hubTransceiver; // the hub's Wormhole transceiver (Solana: its emitter account)
        uint8 hubDecimals; // the hub token's decimals (pump.fun: 6)
    }

    struct Deployed {
        address structsLib;
        address token;
        address manager;
        address managerImpl;
        address transceiver;
        address transceiverImpl;
    }

    // NTT's own release build (solc 0.8.19, via_ir): `FOUNDRY_PROFILE=ntt forge build` (script/build-ntt.sh) first.
    string internal constant NTT_MANAGER = "out-ntt/NttManager.sol/NttManager.json";
    string internal constant NTT_TRANSCEIVER = "out-ntt/WormholeTransceiver.sol/WormholeTransceiver.json";
    string internal constant NTT_PROXY = "out-ntt/ERC1967Proxy.sol/ERC1967Proxy.json";
    string internal constant NTT_STRUCTS = "out-ntt/TransceiverStructs.sol/TransceiverStructs.json";
    string internal constant STRUCTS_ID = "lib/ntt/evm/src/libraries/TransceiverStructs.sol:TransceiverStructs";

    error PredictionMismatch(address predicted, address actual);

    function run() external returns (Deployed memory d) {
        Params memory p = Params({
            deployer: msg.sender,
            wormholeCore: vm.envAddress("WORMHOLE_CORE"),
            wormholeChainId: uint16(vm.envOr("WORMHOLE_CHAIN_ID", uint256(0))),
            consistencyLevel: uint8(vm.envOr("CONSISTENCY_LEVEL", uint256(1))),
            rateLimitDuration: 1 days,
            outboundLimit: vm.envUint("OUTBOUND_LIMIT_LEAF") * 1e18,
            inboundLimit: vm.envUint("INBOUND_LIMIT_LEAF") * 1e18,
            owner: vm.envAddress("OWNER"),
            hubChain: uint16(vm.envOr("HUB_CHAIN", uint256(1))),
            hubManager: vm.envOr("HUB_MANAGER", bytes32(0)),
            hubTransceiver: vm.envOr("HUB_TRANSCEIVER", bytes32(0)),
            hubDecimals: uint8(vm.envOr("HUB_DECIMALS", uint256(6)))
        });
        d = deploy(p);
        console.log("LeafMirror      ", d.token);
        console.log("NttManager      ", d.manager);
        console.log("Transceiver     ", d.transceiver);
    }

    /// @notice Everything between one startBroadcast/stopBroadcast. Tests call this directly.
    function deploy(Params memory p) public returns (Deployed memory d) {
        if (p.wormholeChainId == 0) p.wormholeChainId = IWormholeChainId(p.wormholeCore).chainId();
        vm.startBroadcast(p.deployer);
        // NTT's TransceiverStructs has public functions: it is a linked library, deployed first.
        d.structsLib = vm.deployCode(NTT_STRUCTS);
        uint64 nonce = vm.getNonce(p.deployer);
        // nonce: token; +1: manager implementation; +2: manager proxy (the minter).
        address predicted = vm.computeCreateAddress(p.deployer, nonce + 2);
        d.token = address(new LeafMirror(predicted));
        d.managerImpl = _deployLinked(
            NTT_MANAGER,
            d.structsLib,
            abi.encode(d.token, IManagerBase.Mode.BURNING, p.wormholeChainId, p.rateLimitDuration, false)
        );
        d.manager = vm.deployCode(NTT_PROXY, abi.encode(d.managerImpl, bytes("")));
        if (d.manager != predicted) revert PredictionMismatch(predicted, d.manager);
        NttManager m = NttManager(d.manager);
        m.initialize();

        d.transceiverImpl = _deployLinked(
            NTT_TRANSCEIVER,
            d.structsLib,
            abi.encode(d.manager, p.wormholeCore, p.consistencyLevel, uint8(0), uint16(0), address(0))
        );
        d.transceiver = vm.deployCode(NTT_PROXY, abi.encode(d.transceiverImpl, bytes("")));
        WormholeTransceiver(d.transceiver).initialize();

        m.setTransceiver(d.transceiver);
        m.setThreshold(1);
        m.setOutboundLimit(p.outboundLimit);
        if (p.hubManager != bytes32(0)) {
            m.setPeer(p.hubChain, p.hubManager, p.hubDecimals, p.inboundLimit);
            WormholeTransceiver(d.transceiver).setWormholePeer(p.hubChain, p.hubTransceiver);
        }
        if (p.owner != p.deployer) {
            m.transferPauserCapability(p.owner);
            m.transferOwnership(p.owner); // also moves the transceiver's ownership
        }
        vm.stopBroadcast();
    }

    /// @dev Reads an NTT artifact, links TransceiverStructs at `lib`, appends the constructor args and CREATEs it
    ///      (inside the broadcast, so it is a deployment transaction from the deployer).
    function _deployLinked(string memory artifact, address lib, bytes memory args) internal returns (address a) {
        string memory json = vm.readFile(artifact);
        string memory code = abi.decode(vm.parseJson(json, ".bytecode.object"), (string));
        bytes32 h = keccak256(bytes(STRUCTS_ID));
        string memory ph = string.concat("__$", vm.replace(vm.toString(abi.encodePacked(bytes17(h))), "0x", ""), "$__");
        string memory addr = vm.replace(vm.toLowercase(vm.toString(lib)), "0x", "");
        bytes memory init = bytes.concat(vm.parseBytes(vm.replace(code, ph, addr)), args);
        assembly {
            a := create(0, add(init, 0x20), mload(init))
        }
        require(a != address(0), "linked deploy failed");
    }
}

interface IWormholeChainId {
    function chainId() external view returns (uint16);
}
