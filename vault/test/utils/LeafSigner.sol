// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";

/// @notice A tree of one-time keys: the seed and the tree's identity (kind, epoch) under a vault's public seed.
struct Keys {
    bytes32 seed;
    bytes32 pubSeed;
    uint256 kind;
    uint256 epoch;
}

/// @notice Test-side signer: key derivation, WOTS+ signing and Merkle trees, written from the specification (the same
///         one model/leaf.py implements). The vector tests check it against the Python output byte for byte.
library LeafSigner {
    uint256 internal constant LEN = 67;
    uint256 internal constant HEIGHT = 12;
    uint256 internal constant LEAVES = 4096;

    function pubSeedOf(bytes32 seed) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(seed, "everleaf/leafvault/v1/pubseed"));
    }

    function label(uint256 kind, uint256 epoch, uint256 leaf) internal pure returns (string memory) {
        string memory treeName = kind == 0 ? Strings.toString(epoch) : string.concat("g", Strings.toString(epoch));
        return string.concat("everleaf/leafvault/v1/", treeName, "/", Strings.toString(leaf));
    }

    function leafKey(Keys memory k, uint256 leaf) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(k.seed, label(k.kind, k.epoch, leaf)));
    }

    function adrs(uint256 t, uint256 kind, uint256 epoch, uint256 a, uint256 b, uint256 c)
        internal
        pure
        returns (bytes32)
    {
        return bytes32(t << 248 | kind << 240 | epoch << 208 | a << 176 | b << 160 | c << 144);
    }

    function chain(Keys memory k, bytes32 x, uint256 start, uint256 steps, uint256 leaf, uint256 i)
        internal
        pure
        returns (bytes32)
    {
        bytes32 ps = k.pubSeed;
        uint256 base = uint256(adrs(0, k.kind, k.epoch, leaf, i, 0));
        // Scratch above the free memory pointer (not allocated): a long test signs thousands of times.
        assembly ("memory-safe") {
            let m := mload(0x40)
            mstore(m, ps)
            for { let s := start } lt(s, add(start, steps)) { s := add(s, 1) } {
                mstore(add(m, 0x20), or(base, shl(144, s)))
                mstore(add(m, 0x40), x)
                x := keccak256(m, 0x60)
            }
        }
        return x;
    }

    function digits(bytes32 digest) internal pure returns (uint256[LEN] memory d) {
        uint256 csum;
        for (uint256 j; j < 32; ++j) {
            uint8 b = uint8(digest[j]);
            d[2 * j] = b >> 4;
            d[2 * j + 1] = b & 15;
            csum += 30 - (b >> 4) - (b & 15);
        }
        d[64] = (csum >> 8) & 15;
        d[65] = (csum >> 4) & 15;
        d[66] = csum & 15;
    }

    function secrets(Keys memory k, uint256 leaf) internal pure returns (bytes32[LEN] memory sk) {
        bytes32 lk = leafKey(k, leaf);
        for (uint256 i; i < LEN; ++i) {
            sk[i] = keccak256(abi.encodePacked(lk, i));
        }
    }

    function leafHash(Keys memory k, uint256 leaf) internal pure returns (bytes32) {
        bytes32[LEN] memory sk = secrets(k, leaf);
        bytes32[LEN] memory pk;
        for (uint256 i; i < LEN; ++i) {
            pk[i] = chain(k, sk[i], 0, 15, leaf, i);
        }
        return keccak256(abi.encodePacked(k.pubSeed, adrs(1, k.kind, k.epoch, leaf, 0, 0), pk));
    }

    function sign(Keys memory k, uint256 leaf, bytes32 digest) internal pure returns (bytes32[LEN] memory sig) {
        bytes32[LEN] memory sk = secrets(k, leaf);
        uint256[LEN] memory d = digits(digest);
        for (uint256 i; i < LEN; ++i) {
            sig[i] = chain(k, sk[i], 0, d[i], leaf, i);
        }
    }

    /// @notice Test-only stand-in for a leaf nobody holds a key for (matches model/leaf.py filler()).
    function filler(uint256 i) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked("everleaf/test-filler", i));
    }

    /// @notice A tree in heap order (nodes[1] = root, leaf i at nodes[4096 + i]): real keys at the `real` indices,
    ///         filler leaves elsewhere.
    function tree(Keys memory k, uint256[] memory real) internal pure returns (bytes32[] memory nodes) {
        nodes = new bytes32[](2 * LEAVES);
        for (uint256 i; i < LEAVES; ++i) {
            nodes[LEAVES + i] = filler(i);
        }
        for (uint256 j; j < real.length; ++j) {
            nodes[LEAVES + real[j]] = leafHash(k, real[j]);
        }
        build(k, nodes);
    }

    /// @notice Fill the inner nodes of a heap-ordered tree whose leaves are set.
    function build(Keys memory k, bytes32[] memory nodes) internal pure {
        for (uint256 h = 1; h <= HEIGHT; ++h) {
            uint256 first = LEAVES >> h;
            for (uint256 j; j < first; ++j) {
                uint256 n = first + j;
                nodes[n] = keccak256(
                    abi.encodePacked(k.pubSeed, adrs(2, k.kind, k.epoch, j, h, 0), nodes[2 * n], nodes[2 * n + 1])
                );
            }
        }
    }

    function path(bytes32[] memory nodes, uint256 leaf) internal pure returns (bytes32[HEIGHT] memory p) {
        uint256 n = LEAVES + leaf;
        for (uint256 h; h < HEIGHT; ++h) {
            p[h] = nodes[n ^ 1];
            n >>= 1;
        }
    }

    function root(bytes32[] memory nodes) internal pure returns (bytes32) {
        return nodes[1];
    }
}
