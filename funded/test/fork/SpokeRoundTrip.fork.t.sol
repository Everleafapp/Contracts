// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test, Vm} from "forge-std/Test.sol";
import {NttManager} from "ntt/NttManager/NttManager.sol";
import {IManagerBase} from "ntt/interfaces/IManagerBase.sol";
import {INttManager} from "ntt/interfaces/INttManager.sol";
import {INttToken} from "ntt/interfaces/INttToken.sol";
import {IRateLimiter} from "ntt/interfaces/IRateLimiter.sol";
import {IWormholeTransceiver} from "ntt/interfaces/IWormholeTransceiver.sol";
import {WormholeTransceiver} from "ntt/Transceiver/WormholeTransceiver/WormholeTransceiver.sol";
import {DummyTokenDifferentDecimals} from "ntt/mocks/DummyToken.sol";
import {IWormhole} from "wormhole-solidity-sdk/interfaces/IWormhole.sol";
import {WormholeSimulator} from "wormhole-solidity-sdk/testing/helpers/WormholeSimulator.sol";
import {LeafMirror} from "../../src/LeafMirror.sol";
import {DeploySpoke} from "../../script/DeploySpoke.s.sol";

/// @notice Full LEAF round trip on a Base mainnet fork, with Wormhole's own guardian simulator (NTT's test helper)
///         standing in for the guardians. The Solana hub is modelled by an EVM NttManager in LOCKING mode on Wormhole
///         chain 1 holding a 6-decimal token, like a pump.fun mint. The spoke is deployed by our own script.
///         Read-only fork: nothing is sent to any network.
contract SpokeRoundTripForkTest is Test {
    address constant BASE_CORE = 0xbebdb6C8ddC678FfA9f8748f85C815C556Dd8ac6;
    uint256 constant FORK_BLOCK = 39_000_000;
    uint256 constant DEVNET_GUARDIAN_PK = 0xcfb12303a19cde580bb4dd771639b0d26bc68353645571a8cff516ab2ee113a0;
    uint16 constant HUB_CHAIN = 1; // Solana's Wormhole chain id
    uint16 constant SPOKE_CHAIN = 30; // Base
    uint256 constant HUB_EVM_ID = 900_001; // any id that is not Base's, so the two transceivers see two "forks"
    uint256 constant BASE_EVM_ID = 8453;

    uint256 constant OUTBOUND = 1_000_000e18; // LEAF per day out of the spoke
    uint256 constant INBOUND = 2_000_000e18; // LEAF per day into the spoke from the hub
    uint256 constant HUB_LIMIT = 1_000_000_000e6;

    WormholeSimulator guardian;
    IWormhole wormhole = IWormhole(BASE_CORE);

    DummyTokenDifferentDecimals hubToken;
    NttManager hub;
    WormholeTransceiver hubTx;

    DeploySpoke.Deployed spoke;
    LeafMirror leaf;
    NttManager spokeMgr;
    WormholeTransceiver spokeTx;

    address deployer = makeAddr("deployer");
    address owner = makeAddr("owner");
    address alice = makeAddr("alice"); // on Solana
    address bob = makeAddr("bob"); // on Base

    function setUp() public {
        vm.createSelectFork("base", FORK_BLOCK);
        guardian = new WormholeSimulator(BASE_CORE, DEVNET_GUARDIAN_PK);

        // --- the hub (stand-in for the Solana program, lock mode) ---
        vm.chainId(HUB_EVM_ID);
        hubToken = new DummyTokenDifferentDecimals(6);
        // the hub uses the same NTT release build (deployed and wired by a helper, then handed to this test)
        HubDeployer hd = new HubDeployer();
        (hub, hubTx) = hd.deployHub(address(hubToken), HUB_CHAIN, BASE_CORE, HUB_LIMIT, address(this));

        // --- the spoke, by our deploy script ---
        vm.chainId(BASE_EVM_ID);
        DeploySpoke script = new DeploySpoke();
        spoke = script.deploy(
            DeploySpoke.Params({
                deployer: deployer,
                wormholeCore: BASE_CORE,
                wormholeChainId: SPOKE_CHAIN,
                consistencyLevel: 1,
                rateLimitDuration: 1 days,
                outboundLimit: OUTBOUND,
                inboundLimit: INBOUND,
                owner: owner,
                hubChain: HUB_CHAIN,
                hubManager: _b(address(hub)),
                hubTransceiver: _b(address(hubTx)),
                hubDecimals: 6
            })
        );
        leaf = LeafMirror(spoke.token);
        spokeMgr = NttManager(spoke.manager);
        spokeTx = WormholeTransceiver(spoke.transceiver);

        vm.chainId(HUB_EVM_ID);
        hub.setPeer(SPOKE_CHAIN, _b(spoke.manager), 18, HUB_LIMIT);
        hubTx.setWormholePeer(SPOKE_CHAIN, _b(spoke.transceiver));

        hubToken.mintDummy(alice, 2_000_000_000e6); // more than exists, to test the cap
    }

    // ------------------------------------------------------------------ helpers

    function _b(address a) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(a)));
    }

    function _hubSend(uint256 amount6, address to) internal returns (bytes memory vaa) {
        vm.chainId(HUB_EVM_ID);
        vm.startPrank(alice);
        hubToken.approve(address(hub), amount6);
        vm.recordLogs();
        hub.transfer(amount6, SPOKE_CHAIN, _b(to));
        vm.stopPrank();
        vaa = _sign(HUB_CHAIN);
    }

    function _sign(uint16 from) internal view returns (bytes memory) {
        Vm.Log[] memory entries = guardian.fetchWormholeMessageFromLog(vm.getRecordedLogs());
        assertEq(entries.length, 1, "one wormhole message");
        return guardian.fetchSignedMessageFromLogs(entries[0], from);
    }

    function _toSpoke(bytes memory vaa) internal {
        vm.chainId(BASE_EVM_ID);
        spokeTx.receiveMessage(vaa);
    }

    // ------------------------------------------------------------------ wiring

    /// @notice What goes on chain is NTT's release build and fits the EIP-170 limit.
    function test_codeSizesFit() public view {
        assertLe(spoke.managerImpl.code.length, 24_576, "NttManager <= 24,576 bytes");
        assertLe(spoke.transceiverImpl.code.length, 24_576);
        assertLe(spoke.token.code.length, 24_576);
    }

    function test_wiring() public view {
        assertEq(leaf.minter(), spoke.manager, "minter = manager proxy");
        assertEq(spokeMgr.token(), spoke.token);
        assertEq(spokeMgr.getMode(), uint8(IManagerBase.Mode.BURNING));
        assertEq(spokeMgr.getThreshold(), 1);
        assertEq(spokeMgr.owner(), owner, "owner moved");
        assertEq(spokeTx.owner(), owner, "transceiver follows the manager");
        assertEq(spokeMgr.pauser(), owner);
        assertEq(spokeMgr.getPeer(HUB_CHAIN).peerAddress, _b(address(hub)));
        assertEq(spokeMgr.getPeer(HUB_CHAIN).tokenDecimals, 6);
        assertEq(spokeTx.getWormholePeer(HUB_CHAIN), _b(address(hubTx)));
        assertEq(spokeMgr.getCurrentOutboundCapacity(), OUTBOUND);
        assertEq(spokeMgr.getCurrentInboundCapacity(HUB_CHAIN), INBOUND);
        assertEq(leaf.totalSupply(), 0);
        assertEq(leaf.decimals(), 18);
        assertEq(leaf.name(), "LEAF");
        assertEq(leaf.symbol(), "LEAF");
    }

    function test_deployerKeepsNoPower() public {
        vm.chainId(BASE_EVM_ID);
        vm.prank(deployer);
        vm.expectRevert();
        spokeMgr.setPeer(2, _b(address(1)), 18, 1);
        vm.prank(deployer);
        vm.expectRevert();
        spokeMgr.setOutboundLimit(type(uint64).max);
    }

    // ------------------------------------------------------------------ round trip

    function test_roundTrip() public {
        // Solana -> Base: lock 5 LEAF on the hub, 5e18 minted to bob.
        bytes memory vaa = _hubSend(5e6, bob);
        assertEq(hubToken.balanceOf(address(hub)), 5e6, "locked on the hub");
        _toSpoke(vaa);
        assertEq(leaf.balanceOf(bob), 5e18, "minted 1:1 (6 -> 18 decimals)");
        assertEq(leaf.totalSupply(), 5e18);

        // replay is refused
        vm.expectRevert();
        spokeTx.receiveMessage(vaa);

        // Base -> Solana: bob sends 2 LEAF back, burned here, unlocked there.
        vm.chainId(BASE_EVM_ID);
        vm.startPrank(bob);
        leaf.approve(spoke.manager, 2e18);
        vm.recordLogs();
        spokeMgr.transfer(2e18, HUB_CHAIN, _b(alice));
        vm.stopPrank();
        assertEq(leaf.totalSupply(), 3e18, "burned on the spoke");
        assertEq(leaf.balanceOf(spoke.manager), 0, "manager keeps nothing");
        bytes memory back = _sign(SPOKE_CHAIN);

        vm.chainId(HUB_EVM_ID);
        uint256 aliceBefore = hubToken.balanceOf(alice);
        hubTx.receiveMessage(back);
        assertEq(hubToken.balanceOf(alice) - aliceBefore, 2e6, "unlocked on the hub");
        assertEq(hubToken.balanceOf(address(hub)) * 1e12, leaf.totalSupply(), "locked == minted");
    }

    function test_dustIsRefused() public {
        _toSpoke(_hubSend(5e6, bob));
        vm.startPrank(bob);
        leaf.approve(spoke.manager, 1e18 + 1);
        vm.expectRevert(abi.encodeWithSelector(INttManager.TransferAmountHasDust.selector, 1e18 + 1, 1));
        spokeMgr.transfer(1e18 + 1, HUB_CHAIN, _b(alice));
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ rate limits

    function test_outboundLimit() public {
        _toSpoke(_hubSend(1_500_000e6, bob)); // inbound limit is 2M, so this mints at once
        assertEq(leaf.balanceOf(bob), 1_500_000e18);
        vm.startPrank(bob);
        leaf.approve(spoke.manager, type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(IRateLimiter.NotEnoughCapacity.selector, OUTBOUND, OUTBOUND + 1e18));
        spokeMgr.transfer(OUTBOUND + 1e18, HUB_CHAIN, _b(alice));

        // queued instead: tokens burn now, the message leaves after the window
        uint64 seq = spokeMgr.transfer(OUTBOUND + 1e18, HUB_CHAIN, _b(alice), _b(bob), true, new bytes(1));
        vm.stopPrank();
        assertEq(leaf.totalSupply(), 1_500_000e18 - OUTBOUND - 1e18);
        vm.expectRevert();
        spokeMgr.completeOutboundQueuedTransfer(seq);
        vm.warp(block.timestamp + 1 days + 1);
        spokeMgr.completeOutboundQueuedTransfer(seq);
    }

    function test_inboundLimitQueues() public {
        bytes memory vaa = _hubSend(2_500_000e6, bob); // over the 2M inbound limit
        vm.recordLogs();
        _toSpoke(vaa);
        assertEq(leaf.totalSupply(), 0, "queued, not minted");
        bytes32 digest;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == keccak256("InboundTransferQueued(bytes32)")) digest = abi.decode(logs[i].data, (bytes32));
        }
        assertTrue(digest != bytes32(0), "queued event");
        vm.expectRevert();
        spokeMgr.completeInboundQueuedTransfer(digest);
        vm.warp(block.timestamp + 1 days + 1);
        spokeMgr.completeInboundQueuedTransfer(digest);
        assertEq(leaf.balanceOf(bob), 2_500_000e18);
    }

    function test_ownerCanTightenLimits() public {
        vm.chainId(BASE_EVM_ID);
        vm.prank(owner);
        spokeMgr.setInboundLimit(10e18, HUB_CHAIN);
        bytes memory vaa = _hubSend(11e6, bob);
        _toSpoke(vaa);
        assertEq(leaf.totalSupply(), 0, "11 > 10: queued");
    }

    // ------------------------------------------------------------------ cap

    /// @notice Even a hub that misbehaves (here: it locks 2B) can never take the spoke over 1B.
    function test_capNeverExceeded() public {
        vm.chainId(BASE_EVM_ID);
        vm.prank(owner);
        spokeMgr.setInboundLimit(uint256(type(uint64).max) * 1e10, HUB_CHAIN);
        vm.chainId(HUB_EVM_ID);
        hub.setOutboundLimit(uint256(type(uint64).max));

        _toSpoke(_hubSend(999_999_999e6, bob));
        assertEq(leaf.totalSupply(), 999_999_999e18);
        bytes memory over = _hubSend(2e6, bob);
        vm.chainId(BASE_EVM_ID);
        vm.expectRevert(abi.encodeWithSelector(LeafMirror.CapExceeded.selector, 999_999_999e18, 2e18));
        spokeTx.receiveMessage(over);
        _toSpoke(_hubSend(1e6, bob));
        assertEq(leaf.totalSupply(), leaf.MAX_SUPPLY(), "exactly the cap");
    }

    function test_onlyManagerMintsOrBurns() public {
        vm.expectRevert(abi.encodeWithSelector(INttToken.CallerNotMinter.selector, address(this)));
        leaf.mint(address(this), 1);
        vm.expectRevert(abi.encodeWithSelector(INttToken.CallerNotMinter.selector, owner));
        vm.prank(owner);
        leaf.burn(0);
        vm.expectRevert(LeafMirror.MinterIsFixed.selector);
        vm.prank(spoke.manager);
        leaf.setMinter(owner);
    }
}

/// @dev Deploys and wires a LOCKING-mode NTT manager + transceiver from the release artifacts (the hub stand-in),
///      then hands ownership to `owner`. NTT lets only the deployer initialize, so this helper does it.
contract HubDeployer is DeploySpoke {
    function deployHub(address token, uint16 chain, address core, uint256 limit, address owner)
        external
        returns (NttManager m, WormholeTransceiver t)
    {
        address lib = vm.deployCode(NTT_STRUCTS);
        address impl =
            _deployLinked(NTT_MANAGER, lib, abi.encode(token, IManagerBase.Mode.LOCKING, chain, uint64(1 days), false));
        m = NttManager(vm.deployCode(NTT_PROXY, abi.encode(impl, bytes(""))));
        m.initialize();
        address timpl =
            _deployLinked(NTT_TRANSCEIVER, lib, abi.encode(address(m), core, uint8(1), uint8(0), uint16(0), address(0)));
        t = WormholeTransceiver(vm.deployCode(NTT_PROXY, abi.encode(timpl, bytes(""))));
        t.initialize();
        m.setTransceiver(address(t));
        m.setThreshold(1);
        m.setOutboundLimit(limit);
        m.transferOwnership(owner);
    }
}
