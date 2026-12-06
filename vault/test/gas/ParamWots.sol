// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @notice Parameter study only (GAS.md): WOTS+ and the Merkle path for any n in {24, 32} and log2(w) in {2, 4, 8},
///         with the signature and path packed at n bytes per value in calldata, as a vault built for those
///         parameters would take them. Same tweakable-hash construction as src/LeafVerifier.sol; values are
///         truncated to n bytes (the high bytes of keccak256) and the digest is cut to its first n bytes.
contract ParamWots {
    struct P {
        uint256 n; // bytes
        uint256 logw;
        uint256 len1;
        uint256 len2;
    }

    function params(uint256 n, uint256 logw) public pure returns (P memory p) {
        p.n = n;
        p.logw = logw;
        p.len1 = (8 * n) / logw;
        uint256 maxCsum = p.len1 * ((1 << logw) - 1);
        uint256 bits;
        while ((1 << bits) <= maxCsum) bits++;
        p.len2 = (bits + logw - 1) / logw;
    }

    function digits(P memory p, bytes32 digest) public pure returns (uint256[] memory d) {
        uint256 w1 = (1 << p.logw) - 1;
        d = new uint256[](p.len1 + p.len2);
        uint256 csum;
        for (uint256 i; i < p.len1; ++i) {
            d[i] = (uint256(digest) >> (256 - p.logw * (i + 1))) & w1;
            csum += w1 - d[i];
        }
        for (uint256 j; j < p.len2; ++j) {
            d[p.len1 + j] = (csum >> (p.logw * (p.len2 - 1 - j))) & w1;
        }
    }

    function _mask(uint256 n) internal pure returns (uint256) {
        return n == 32 ? type(uint256).max : ~((uint256(1) << (256 - 8 * n)) - 1);
    }

    function _h3(bytes32 a, uint256 adrs, bytes32 x, uint256 mask) internal pure returns (bytes32 r) {
        assembly {
            let m := mload(0x40)
            mstore(m, a)
            mstore(add(m, 0x20), adrs)
            mstore(add(m, 0x40), x)
            r := and(keccak256(m, 0x60), mask)
        }
    }

    struct C {
        uint256 n;
        uint256 logw;
        uint256 len1;
        uint256 len;
        uint256 w1;
        uint256 mask;
        uint256 csum;
        uint256 digest;
        uint256 leafIndex;
    }

    /// @notice Recover the root from a packed signature + path. Measured by the gas test.
    function recoverRoot(
        uint256 n,
        uint256 logw,
        bytes calldata sig,
        bytes calldata path,
        bytes32 digest,
        bytes32 pubSeed,
        uint256 leafIndex
    ) external pure returns (bytes32) {
        C memory c = _ctx(n, logw, digest, leafIndex);
        return _merkle(n, _leaf(c, sig, pubSeed), leafIndex, path, pubSeed);
    }

    function _ctx(uint256 n, uint256 logw, bytes32 digest, uint256 leafIndex) internal pure returns (C memory c) {
        P memory p = params(n, logw);
        c.n = n;
        c.logw = logw;
        c.len1 = p.len1;
        c.len = p.len1 + p.len2;
        c.w1 = (1 << logw) - 1;
        c.mask = _mask(n);
        c.digest = uint256(digest) & c.mask;
        c.leafIndex = leafIndex;
        for (uint256 i; i < p.len1; ++i) {
            c.csum += c.w1 - ((c.digest >> (256 - logw * (i + 1))) & c.w1);
        }
    }

    function _leaf(C memory c, bytes calldata sig, bytes32 pubSeed) internal pure returns (bytes32 leaf) {
        assembly {
            // The same tight step loop as src/LeafVerifier.sol, plus the truncation mask.
            function walk(m, x, a, end, mask) -> r {
                let m20 := add(m, 0x20)
                let m40 := add(m, 0x40)
                for {} lt(a, end) { a := add(a, 0x1000000000000000000000000000000000000) } {
                    mstore(m20, a)
                    mstore(m40, x)
                    x := and(keccak256(m, 0x60), mask)
                }
                r := x
            }
            let m := mload(0x40)
            let pk := add(m, 0x80)
            mstore(m, pubSeed)
            for { let i := 0 } lt(i, mload(add(c, 0x60))) { i := add(i, 1) } {
                let d
                switch lt(i, mload(add(c, 0x40)))
                case 1 {
                    d := and(
                        shr(sub(256, mul(mload(add(c, 0x20)), add(i, 1))), mload(add(c, 0xe0))),
                        mload(add(c, 0x80))
                    )
                }
                default {
                    d := and(
                        shr(mul(mload(add(c, 0x20)), sub(sub(mload(add(c, 0x60)), 1), i)), mload(add(c, 0xc0))),
                        mload(add(c, 0x80))
                    )
                }
                let x := and(calldataload(add(sig.offset, mul(i, mload(c)))), mload(add(c, 0xa0)))
                let ad := or(shl(176, mload(add(c, 0x100))), shl(160, i))
                x := walk(m, x, or(ad, shl(144, d)), or(ad, shl(144, mload(add(c, 0x80)))), mload(add(c, 0xa0)))
                mstore(add(pk, shl(5, i)), x)
            }
            mstore(sub(pk, 0x40), pubSeed)
            mstore(sub(pk, 0x20), or(shl(248, 1), shl(176, mload(add(c, 0x100)))))
            leaf := and(keccak256(sub(pk, 0x40), add(0x40, shl(5, mload(add(c, 0x60))))), mload(add(c, 0xa0)))
        }
    }

    function merkle(uint256 n, bytes32 leaf, uint256 leafIndex, bytes calldata path, bytes32 pubSeed)
        external
        pure
        returns (bytes32)
    {
        return _merkle(n, leaf, leafIndex, path, pubSeed);
    }

    function _merkle(uint256 n, bytes32 leaf, uint256 leafIndex, bytes calldata path, bytes32 pubSeed)
        internal
        pure
        returns (bytes32 node)
    {
        uint256 mask = _mask(n);
        node = leaf;
        assembly {
            let m := mload(0x40)
            mstore(m, pubSeed)
            for { let h := 0 } lt(h, 12) { h := add(h, 1) } {
                let sib := and(calldataload(add(path.offset, mul(h, n))), mask)
                let up := add(h, 1)
                mstore(add(m, 0x20), or(shl(249, 1), or(shl(176, shr(up, leafIndex)), shl(160, up))))
                switch and(shr(h, leafIndex), 1)
                case 0 {
                    mstore(add(m, 0x40), node)
                    mstore(add(m, 0x60), sib)
                }
                default {
                    mstore(add(m, 0x40), sib)
                    mstore(add(m, 0x60), node)
                }
                node := and(keccak256(m, 0x80), mask)
            }
        }
    }

    // ------------------------------------------------------------------ test-side signer for the same parameters

    function chain(bytes32 pubSeed, uint256 leafIndex, uint256 i, bytes32 x, uint256 from, uint256 to, uint256 mask)
        public
        pure
        returns (bytes32)
    {
        uint256 ad = (leafIndex << 176) | (i << 160);
        for (uint256 s = from; s < to; ++s) {
            x = _h3(pubSeed, ad | (s << 144), x, mask);
        }
        return x;
    }

    struct K {
        uint256 n;
        uint256 mask;
        uint256 w1;
        bytes32 seed;
        bytes32 pubSeed;
        uint256 leafIndex;
    }

    function keygenSign(uint256 n, uint256 logw, bytes32 seed, bytes32 pubSeed, uint256 leafIndex, bytes32 digest)
        external
        pure
        returns (bytes memory sig, bytes32 leaf)
    {
        K memory k = K(n, _mask(n), (1 << logw) - 1, seed, pubSeed, leafIndex);
        uint256[] memory d = digits(params(n, logw), bytes32(uint256(digest) & k.mask));
        bytes32[] memory pk = new bytes32[](d.length);
        for (uint256 i; i < d.length; ++i) {
            bytes32 s;
            (s, pk[i]) = _one(k, i, d[i]);
            sig = bytes.concat(sig, _trunc(s, n));
        }
        leaf = bytes32(
            uint256(keccak256(abi.encodePacked(pubSeed, (uint256(1) << 248) | (leafIndex << 176), pk))) & k.mask
        );
    }

    function _one(K memory k, uint256 i, uint256 d) internal pure returns (bytes32 s, bytes32 pk) {
        bytes32 sk = bytes32(uint256(keccak256(abi.encode(k.seed, k.leafIndex, i))) & k.mask);
        s = chain(k.pubSeed, k.leafIndex, i, sk, 0, d, k.mask);
        pk = chain(k.pubSeed, k.leafIndex, i, s, d, k.w1, k.mask);
    }

    function _trunc(bytes32 x, uint256 n) internal pure returns (bytes memory b) {
        b = new bytes(n);
        for (uint256 i; i < n; ++i) {
            b[i] = x[i];
        }
    }
}
