// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {LeafVerifier} from "../../src/LeafVerifier.sol";

/// @dev Exposes the library over real calldata.
contract VerifierHarness {
    function leafFromSig(
        bytes32[67] calldata sig,
        bytes32 digest,
        bytes32 pubSeed,
        uint256 kind,
        uint256 epoch,
        uint256 leaf
    ) external pure returns (bytes32) {
        return LeafVerifier.leafFromSig(sig, digest, pubSeed, kind, epoch, leaf);
    }

    function rootFromPath(
        bytes32 leaf,
        uint256 idx,
        bytes32[12] calldata path,
        bytes32 pubSeed,
        uint256 kind,
        uint256 epoch
    ) external pure returns (bytes32) {
        return LeafVerifier.rootFromPath(leaf, idx, path, pubSeed, kind, epoch);
    }

    function verify(
        bytes32[67] calldata sig,
        bytes32 digest,
        uint256 idx,
        bytes32[12] calldata path,
        bytes32 root,
        bytes32 pubSeed,
        uint256 kind,
        uint256 epoch
    ) external pure returns (bool) {
        return LeafVerifier.verify(sig, digest, idx, path, root, pubSeed, kind, epoch);
    }

    function digits(bytes32 digest) external pure returns (uint256[67] memory) {
        return LeafVerifier.digits(digest);
    }
}

