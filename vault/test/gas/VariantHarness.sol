// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {LeafVerifier} from "../../src/LeafVerifier.sol";
import {LeafVerifierW4} from "./variants/LeafVerifierW4.sol";
import {LeafVerifierW256} from "./variants/LeafVerifierW256.sol";

/// @notice root(sig, digest, pubSeed, leafIndex, path) for each Winternitz variant, over real calldata (kind 0, epoch 0).
contract HarnessW4 {
    function root(bytes32[133] calldata sig, bytes32 digest, bytes32 pubSeed, uint256 idx, bytes32[12] calldata path)
        external
        pure
        returns (bytes32)
    {
        return LeafVerifierW4.rootFromPath(
            LeafVerifierW4.leafFromSig(sig, digest, pubSeed, 0, 0, idx), idx, path, pubSeed, 0, 0
        );
    }
}

contract HarnessW16 {
    function root(bytes32[67] calldata sig, bytes32 digest, bytes32 pubSeed, uint256 idx, bytes32[12] calldata path)
        external
        pure
        returns (bytes32)
    {
        return
            LeafVerifier.rootFromPath(
                LeafVerifier.leafFromSig(sig, digest, pubSeed, 0, 0, idx), idx, path, pubSeed, 0, 0
            );
    }
}

contract HarnessW256 {
    function root(bytes32[34] calldata sig, bytes32 digest, bytes32 pubSeed, uint256 idx, bytes32[12] calldata path)
        external
        pure
        returns (bytes32)
    {
        return LeafVerifierW256.rootFromPath(
            LeafVerifierW256.leafFromSig(sig, digest, pubSeed, 0, 0, idx), idx, path, pubSeed, 0, 0
        );
    }
}
