// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title LeafVerifier
/// @notice WOTS+ one-time signatures over keccak256, under a Merkle tree of height 12.
/// @dev Parameters (chosen by the gas study in GAS.md): n = 32 bytes, Winternitz w = 16, so a 32-byte digest is signed
///      as 64 base-16 digits plus 3 checksum digits: 67 hash chains of 15 steps each. Only LOG_W may be changed (to
///      2 or 8 for the gas study variants); the reference model and signers are written for LOG_W = 4.
///
///      Every hash is a tweakable hash: H(pubSeed, adrs, data) = keccak256(pubSeed || adrs || data), where adrs is one
///      32-byte word: type << 248 | kind << 240 | epoch << 208 | a << 176 | b << 160 | c << 144
///        type 0, chain step: a = leaf, b = chain, c = step
///        type 1, leaf (the 67 chain ends compressed into one leaf): a = leaf
///        type 2, tree node: a = node index at its height, b = height (1..12)
///      kind 0 is a vault's main tree, kind 1 its guardian tree; epoch is the tree's number.
///
///      A signature is checked by finishing each chain from the signed position to the end, compressing the ends into a
///      leaf, and hashing the leaf up its authentication path to a root. The caller compares that root with the one it
///      stores. The functions never revert on a bad signature: a wrong signature simply yields a different root.
library LeafVerifier {
    /// @notice Hash output size in bytes (keccak256, untruncated).
    uint256 internal constant N = 32;
    /// @notice Winternitz parameter and its log2. Literals, because inline assembly reads them; script/gas-variants.py
    ///         rewrites this block for the w = 4 and w = 256 variants measured in GAS.md.
    uint256 internal constant LOG_W = 4;
    uint256 internal constant W = 16;
    /// @notice Message digits (256 / LOG_W), checksum digits (enough base-W digits for LEN1 * (W - 1)), chains.
    uint256 internal constant LEN1 = 64;
    uint256 internal constant LEN2 = 3;
    uint256 internal constant LEN = 67;
    uint256 private constant W1 = 15; // W - 1, the last chain step
    uint256 private constant LEAF_INPUT = 0x8a0; // 0x40 + LEN * 0x20: pubSeed | leaf adrs | pk_0 .. pk_{LEN-1}
    /// @notice Tree height and leaf count.
    uint256 internal constant HEIGHT = 12;
    uint256 internal constant LEAVES = 4096;

    uint256 internal constant KIND_MAIN = 0;
    uint256 internal constant KIND_GUARDIAN = 1;

    uint256 private constant STEP = 0x1000000000000000000000000000000000000; // 1 << 144: one chain step in adrs
    uint256 private constant T_LEAF = 0x0100000000000000000000000000000000000000000000000000000000000000; // 1 << 248
    uint256 private constant T_NODE = 0x0200000000000000000000000000000000000000000000000000000000000000; // 2 << 248

    /// @notice The base-W digits a digest is signed as: LEN1 message digits (most significant first), then the LEN2
    ///         checksum digits of sum(W - 1 - digit).
    function digits(bytes32 digest) internal pure returns (uint256[LEN] memory d) {
        uint256 csum;
        for (uint256 i; i < LEN1; ++i) {
            uint256 x = (uint256(digest) >> (256 - LOG_W * (i + 1))) & W1;
            d[i] = x;
            csum += W1 - x;
        }
        for (uint256 j; j < LEN2; ++j) {
            d[LEN1 + j] = (csum >> (LOG_W * (LEN2 - 1 - j))) & W1;
        }
    }

    /// @notice The leaf a signature recovers for `digest`. Equal to the signer's real leaf only if the signature is valid.
    /// @param sig The LEN chain values, each at the position of its digit.
    /// @param leafIndex Must be below LEAVES (the caller checks).
    function leafFromSig(
        bytes32[LEN] calldata sig,
        bytes32 digest,
        bytes32 pubSeed,
        uint256 kind,
        uint256 epoch,
        uint256 leafIndex
    ) internal pure returns (bytes32 leaf) {
        assembly ("memory-safe") {
            // Scratch above the free memory pointer, never allocated:
            //   m        : pubSeed | adrs | x                        (one chain step = keccak256(m, 0x60))
            //   m + 0x60 : pubSeed | leaf adrs | pk_0 .. pk_{LEN-1}  (the leaf = keccak256(m + 0x60, LEAF_INPUT))
            let m := mload(0x40)
            mstore(m, pubSeed)
            mstore(add(m, 0x60), pubSeed)
            let pre := or(or(shl(240, kind), shl(208, epoch)), shl(176, leafIndex))

            // Checksum over the message digits.
            let csum := 0
            for { let i := 0 } lt(i, LEN1) { i := add(i, 1) } {
                csum := add(csum, sub(W1, and(shr(sub(sub(256, LOG_W), mul(LOG_W, i)), digest), W1)))
            }

            let m20 := add(m, 0x20)
            let m40 := add(m, 0x40)
            for { let i := 0 } lt(i, LEN) { i := add(i, 1) } {
                let d
                switch lt(i, LEN1)
                case 1 { d := and(shr(sub(sub(256, LOG_W), mul(LOG_W, i)), digest), W1) }
                default { d := and(shr(mul(LOG_W, sub(sub(LEN, 1), i)), csum), W1) }

                let x := calldataload(add(sig, shl(5, i)))
                let ad := or(pre, shl(160, i))
                // Walk the chain from step d to the end (step W - 1): adrs = ad | step << 144.
                let end := or(ad, shl(144, W1))
                for { let a := or(ad, shl(144, d)) } lt(a, end) { a := add(a, STEP) } {
                    mstore(m20, a)
                    mstore(m40, x)
                    x := keccak256(m, 0x60)
                }
                mstore(add(m, add(0xa0, shl(5, i))), x) // pk_i
            }
            mstore(add(m, 0x80), or(T_LEAF, pre))
            leaf := keccak256(add(m, 0x60), LEAF_INPUT)
        }
    }

    /// @notice The root a leaf hashes to through its authentication path (path[h] = the sibling at height h).
    function rootFromPath(
        bytes32 leaf,
        uint256 leafIndex,
        bytes32[HEIGHT] calldata path,
        bytes32 pubSeed,
        uint256 kind,
        uint256 epoch
    ) internal pure returns (bytes32 node) {
        assembly ("memory-safe") {
            let m := mload(0x40)
            mstore(m, pubSeed)
            let pre := or(T_NODE, or(shl(240, kind), shl(208, epoch)))
            node := leaf
            for { let h := 0 } lt(h, 12) { h := add(h, 1) } {
                let sib := calldataload(add(path, shl(5, h)))
                let up := add(h, 1)
                mstore(add(m, 0x20), or(pre, or(shl(176, shr(up, leafIndex)), shl(160, up))))
                switch and(shr(h, leafIndex), 1)
                case 0 {
                    mstore(add(m, 0x40), node)
                    mstore(add(m, 0x60), sib)
                }
                default {
                    mstore(add(m, 0x40), sib)
                    mstore(add(m, 0x60), node)
                }
                node := keccak256(m, 0x80)
            }
        }
    }

    /// @notice True if `sig` signs `digest` with leaf `leafIndex` of the tree whose root is `root`.
    function verify(
        bytes32[LEN] calldata sig,
        bytes32 digest,
        uint256 leafIndex,
        bytes32[HEIGHT] calldata path,
        bytes32 root,
        bytes32 pubSeed,
        uint256 kind,
        uint256 epoch
    ) internal pure returns (bool) {
        if (leafIndex >= LEAVES) return false;
        bytes32 leaf = leafFromSig(sig, digest, pubSeed, kind, epoch, leafIndex);
        return rootFromPath(leaf, leafIndex, path, pubSeed, kind, epoch) == root;
    }
}
