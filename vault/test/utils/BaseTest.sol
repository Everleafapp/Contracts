// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {LeafVault} from "../../src/LeafVault.sol";
import {LeafVaultFactory} from "../../src/LeafVaultFactory.sol";
import {LeafSigner, Keys} from "./LeafSigner.sol";

/// @notice Shared setup: a factory, one test seed, a main tree (epoch 0) with real keys at a handful of leaves, and
///         helpers that sign and submit batches as a separate relayer account.
abstract contract BaseTest is Test {
    using LeafSigner for Keys;

    LeafVaultFactory internal factory;
    LeafVault internal vault;

    bytes32 internal constant SEED = keccak256("everleaf test seed 1");
    bytes32 internal constant GSEED = keccak256("everleaf test guardian seed");

    Keys internal mainKeys;
    bytes32 internal firstRoot;
    bytes32 internal salt;

    address internal relayer = makeAddr("relayer");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    uint256 internal constant DEADLINE = 2_000_000_000;

    /// @dev kind => epoch => leaf => auth path, for every real leaf of every tree grown in a test.
    mapping(uint256 => mapping(uint256 => mapping(uint256 => bytes32[12]))) internal paths;
    mapping(uint256 => mapping(uint256 => bytes32)) internal roots;

    function setUp() public virtual {
        vm.warp(1_800_000_000);
        factory = new LeafVaultFactory();
        salt = LeafSigner.pubSeedOf(SEED);
        mainKeys = Keys({seed: SEED, pubSeed: salt, kind: 0, epoch: 0});
        firstRoot = _grow(mainKeys, _defaultLeaves());
        vault = LeafVault(payable(factory.deploy(firstRoot, salt)));
        vm.deal(address(vault), 100 ether);
        vm.txGasPrice(1 gwei);
    }

    function _defaultLeaves() internal pure returns (uint256[] memory r) {
        r = new uint256[](16);
        for (uint256 i; i < 8; ++i) {
            r[i] = i;
        }
        r[8] = 100;
        r[9] = 4078;
        r[10] = 4079;
        r[11] = 4080;
        r[12] = 4081;
        r[13] = 4082;
        r[14] = 4090;
        r[15] = 4095;
    }

    /// @notice Build a tree for `k` with real keys at `real`, remember its paths, return its root.
    function _grow(Keys memory k, uint256[] memory real) internal returns (bytes32 r) {
        bytes32[] memory nodes = LeafSigner.tree(k, real);
        r = LeafSigner.root(nodes);
        roots[k.kind][k.epoch] = r;
        for (uint256 j; j < real.length; ++j) {
            paths[k.kind][k.epoch][real[j]] = LeafSigner.path(nodes, real[j]);
        }
    }

    function _keys(bytes32 seed, uint256 kind, uint256 epoch) internal view returns (Keys memory) {
        return Keys({seed: seed, pubSeed: salt, kind: kind, epoch: epoch});
    }

    // ------------------------------------------------------------------ digests, written from the spec

    function _callsHash(LeafVault.Call[] memory calls) internal pure returns (bytes32) {
        bytes memory packed;
        for (uint256 i; i < calls.length; ++i) {
            packed = abi.encodePacked(
                packed,
                keccak256(
                    abi.encode(
                        keccak256("everleaf/leafvault/v1/call"),
                        calls[i].target,
                        calls[i].value,
                        keccak256(calls[i].data)
                    )
                )
            );
        }
        return keccak256(packed);
    }

    function _execDigest(
        address v,
        uint256 epoch,
        uint256 leaf,
        LeafVault.Call[] memory calls,
        uint256 maxFee,
        uint256 deadline
    ) internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256("everleaf/leafvault/v1/execute"),
                block.chainid,
                v,
                epoch,
                leaf,
                _callsHash(calls),
                maxFee,
                deadline
            )
        );
    }

    function _recoverDigest(address v, uint256 gEpoch, uint256 leaf, bytes32 newRoot, uint256 maxFee, uint256 deadline)
        internal
        view
        returns (bytes32)
    {
        return keccak256(
            abi.encode(
                keccak256("everleaf/leafvault/v1/recover"), block.chainid, v, gEpoch, leaf, newRoot, maxFee, deadline
            )
        );
    }

    // ------------------------------------------------------------------ calls

    function _calls1(address target, uint256 value, bytes memory data)
        internal
        pure
        returns (LeafVault.Call[] memory c)
    {
        c = new LeafVault.Call[](1);
        c[0] = LeafVault.Call(target, value, data);
    }

    function _selfCall(LeafVault v, bytes memory data) internal pure returns (LeafVault.Call[] memory) {
        return _calls1(address(v), 0, data);
    }

    // ------------------------------------------------------------------ signing and submitting

    function _sign(
        LeafVault v,
        Keys memory k,
        uint256 leaf,
        LeafVault.Call[] memory calls,
        uint256 maxFee,
        uint256 deadline
    ) internal view returns (bytes32[67] memory) {
        return LeafSigner.sign(k, leaf, _execDigest(address(v), k.epoch, leaf, calls, maxFee, deadline));
    }

    function _exec(LeafVault v, Keys memory k, uint256 leaf, LeafVault.Call[] memory calls, uint256 maxFee) internal {
        bytes32[67] memory sig = _sign(v, k, leaf, calls, maxFee, DEADLINE);
        vm.prank(relayer, relayer);
        v.execute(sig, leaf, paths[k.kind][k.epoch][leaf], calls, maxFee, DEADLINE);
    }

    function _execMain(uint256 leaf, LeafVault.Call[] memory calls) internal {
        _exec(vault, mainKeys, leaf, calls, 0);
    }

    function _expectExecRevert(
        LeafVault v,
        Keys memory k,
        uint256 leaf,
        LeafVault.Call[] memory calls,
        uint256 maxFee,
        bytes memory err
    ) internal {
        bytes32[67] memory sig = _sign(v, k, leaf, calls, maxFee, DEADLINE);
        bytes32[12] memory p = paths[k.kind][k.epoch][leaf];
        vm.expectRevert(err);
        vm.prank(relayer, relayer);
        v.execute(sig, leaf, p, calls, maxFee, DEADLINE);
    }

    /// @notice Regrow `v` to a new tree from `k` (built here), signed by main leaf `leaf` of `cur`.
    function _regrow(LeafVault v, Keys memory cur, uint256 leaf, Keys memory next, uint256[] memory real)
        internal
        returns (bytes32 newRoot)
    {
        newRoot = _grow(next, real);
        _exec(v, cur, leaf, _selfCall(v, abi.encodeCall(LeafVault.setRoot, (newRoot))), 0);
    }

    function _propose(LeafVault v, Keys memory g, uint256 leaf, bytes32 newRoot, uint256 maxFee) internal {
        bytes32[67] memory sig =
            LeafSigner.sign(g, leaf, _recoverDigest(address(v), g.epoch, leaf, newRoot, maxFee, DEADLINE));
        bytes32[12] memory p = paths[g.kind][g.epoch][leaf];
        vm.prank(relayer, relayer);
        v.proposeRecovery(sig, leaf, p, newRoot, maxFee, DEADLINE);
    }
}
