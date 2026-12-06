// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {LeafVault} from "./LeafVault.sol";

/// @title LeafVaultFactory
/// @notice Deploys Leaf Vaults as ERC-1167 clones at CREATE2 addresses derived from (firstRoot, salt), so a vault's
///         address is known, and can receive funds, before it exists. The salt is also the vault's WOTS+ public seed.
///         A counterfactual vault is deployed by its first spend (deployAndExecute). Anyone may deploy any vault: the
///         address fixes the root and seed, so a third party can only create exactly the vault its owner expects.
contract LeafVaultFactory {
    /// @notice The LeafVault every clone delegates to.
    address public immutable implementation;

    /// @notice True for every vault this factory created.
    mapping(address => bool) public isVault;

    event VaultCreated(address indexed vault, bytes32 indexed firstRoot, bytes32 salt);

    constructor() {
        implementation = address(new LeafVault(address(this)));
    }

    /// @notice The vault address for (firstRoot, salt), deployed or not.
    function predict(bytes32 firstRoot, bytes32 salt) public view returns (address) {
        return Clones.predictDeterministicAddress(implementation, _salt(firstRoot, salt));
    }

    /// @notice Deploy the vault for (firstRoot, salt); returns the existing one if it is already deployed.
    function deploy(bytes32 firstRoot, bytes32 salt) public returns (address vault) {
        vault = predict(firstRoot, salt);
        if (vault.code.length != 0) return vault;
        Clones.cloneDeterministic(implementation, _salt(firstRoot, salt));
        LeafVault(payable(vault)).initialize(firstRoot, salt);
        isVault[vault] = true;
        emit VaultCreated(vault, firstRoot, salt);
    }

    /// @notice Deploy the vault if needed, then run its first signed batch. The caller is the relayer and is repaid
    ///         from the vault (deployment gas included), capped by the signed maxRelayFee.
    function deployAndExecute(
        bytes32 firstRoot,
        bytes32 salt,
        bytes32[67] calldata sig,
        uint256 leafIndex,
        bytes32[12] calldata authPath,
        LeafVault.Call[] calldata calls,
        uint256 maxRelayFee,
        uint256 deadline
    ) external returns (address vault) {
        uint256 gasStart = gasleft();
        vault = deploy(firstRoot, salt);
        // Only the deployment is added: on fork receipts the vault's own fixed overhead already covers this frame.
        uint256 extraGas = gasStart - gasleft();
        LeafVault(payable(vault))
            .executeFromFactory(msg.sender, extraGas, sig, leafIndex, authPath, calls, maxRelayFee, deadline);
    }

    function _salt(bytes32 firstRoot, bytes32 salt) private pure returns (bytes32) {
        return keccak256(abi.encode(firstRoot, salt));
    }
}
