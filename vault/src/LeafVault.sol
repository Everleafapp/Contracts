// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC721Receiver} from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import {IERC1155Receiver} from "@openzeppelin/contracts/token/ERC1155/IERC1155Receiver.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {LeafVerifier} from "./LeafVerifier.sol";

/// @title LeafVault
/// @notice A smart-contract wallet whose only signer is a Merkle tree of WOTS+ one-time keys (hash-based, so
///         quantum-resistant: no elliptic-curve key ever controls it).
///
///         - Main tree: 4,096 leaves, each signs exactly once. Leaves 0..4079 sign any batch of calls; the last 16
///           (4080..4095) are reserved and can only sign calls to the vault itself: regrow (setRoot), setGuardian and
///           cancelRecovery. Each region has its own counter, and a signature for leaf i is accepted only if
///           i >= that counter, which then becomes i + 1 (skipping forward is allowed; going back never is).
///         - Regrow: setRoot installs a fresh tree; the epoch goes up by one and both counters start again.
///         - Guardian (optional, off by default): a second tree that can propose a new main root, which anyone can
///           install after a 7-day delay unless the main tree cancels it first.
///         - Anyone may submit a signed batch (a relayer). The vault repays the relayer's gas in the native coin, never
///           more than the maxRelayFee the signer chose.
///
///         No owner, no admin, no upgrade. Deployed as an ERC-1167 clone by LeafVaultFactory.
contract LeafVault is IERC721Receiver, IERC1155Receiver, ReentrancyGuardTransient {
    struct Call {
        address target;
        uint256 value;
        bytes data;
    }

    // ------------------------------------------------------------------------------------------------ constants

    uint256 public constant LEAVES = 4096;
    /// @notice First reserved leaf: leaves from here on may only sign setRoot, setGuardian and cancelRecovery.
    uint256 public constant RESERVED_START = 4080;
    uint256 public constant RECOVERY_DELAY = 7 days;
    /// @notice Gas the relay refund adds to what the vault measures itself: the 21,000 base, the clone's
    ///         delegatecall, and the work after the measurement (the refund transfer and the event). Calldata is added
    ///         on top at 16 gas a byte, an upper bound. Calibrated on fork receipts (GAS.md): the refund lands within
    ///         about 1% of the relayer's real cost. The total is always capped by the signed maxRelayFee.
    uint256 public constant RELAY_OVERHEAD_GAS = 33_000;

    bytes32 public constant CALL_TAG = keccak256("everleaf/leafvault/v1/call");
    bytes32 public constant EXECUTE_TAG = keccak256("everleaf/leafvault/v1/execute");
    bytes32 public constant RECOVER_TAG = keccak256("everleaf/leafvault/v1/recover");

    /// @notice The factory that deploys and initialises clones of this implementation.
    address public immutable FACTORY;

    // ------------------------------------------------------------------------------------------------ state

    /// @notice Merkle root of the main tree.
    bytes32 public root;
    /// @notice WOTS+ public seed, fixed for the vault's life (the factory salt). Every tree of this vault uses it.
    bytes32 public pubSeed;
    /// @notice Main tree number; goes up by one on every new root.
    uint32 public epoch;
    /// @notice Lowest unused normal leaf (0..4080).
    uint32 public nextLeaf;
    /// @notice Lowest unused reserved leaf (4080..4096).
    uint32 public nextReserved;
    /// @notice Guardian tree number; goes up by one on every setGuardian.
    uint32 public guardianEpoch;
    /// @notice Lowest unused guardian leaf.
    uint32 public nextGuardianLeaf;
    /// @notice When a pending recovery may be executed (0 = none pending).
    uint64 public recoveryReadyAt;
    /// @notice Merkle root of the guardian tree (0 = no guardian).
    bytes32 public guardianRoot;
    /// @notice The main root a guardian proposed (0 = none).
    bytes32 public pendingRoot;

    // ------------------------------------------------------------------------------------------------ events

    event Executed(
        uint32 indexed epoch,
        uint256 indexed leafIndex,
        address indexed relayer,
        bytes32 digest,
        uint256 callCount,
        uint256 relayFee
    );
    event RootRotated(bytes32 indexed oldRoot, bytes32 indexed newRoot, uint32 epoch, bool byGuardian);
    event GuardianSet(bytes32 indexed guardianRoot, uint32 guardianEpoch);
    event GuardianProposed(
        bytes32 indexed newRoot, uint64 readyAt, uint256 guardianLeafIndex, address indexed relayer, uint256 relayFee
    );
    event GuardianExecuted(bytes32 indexed newRoot, uint32 epoch);
    event GuardianCancelled(bytes32 indexed pendingRoot);

    // ------------------------------------------------------------------------------------------------ errors

    error NotFactory();
    error NotSelf();
    error AlreadyInitialized();
    error ZeroRoot();
    error Expired();
    error LeafOutOfRange();
    error LeafUsed();
    error BadSignature();
    error ReservedLeafCall();
    error RelayFeeUnpaid();
    error NoGuardian();
    error NoPendingRecovery();
    error RecoveryNotReady();

    modifier onlySelf() {
        if (msg.sender != address(this)) revert NotSelf();
        _;
    }

    constructor(address factory) {
        FACTORY = factory;
        // The implementation itself can never be initialised or used.
        root = bytes32(uint256(1));
    }

    /// @notice Called once by the factory, in the same transaction that creates the clone.
    function initialize(bytes32 firstRoot, bytes32 seed) external {
        if (msg.sender != FACTORY) revert NotFactory();
        if (root != bytes32(0)) revert AlreadyInitialized();
        if (firstRoot == bytes32(0)) revert ZeroRoot();
        root = firstRoot;
        pubSeed = seed;
        nextReserved = uint32(RESERVED_START);
    }

    receive() external payable {}

    // ------------------------------------------------------------------------------------------------ signed entry points

    /// @notice Run a batch of calls signed by main-tree leaf `leafIndex`, and repay the caller's gas.
    /// @param sig WOTS+ signature (67 chain values) of executeDigest(leafIndex, calls, maxRelayFee, deadline).
    /// @param authPath The leaf's 12 Merkle siblings, bottom first.
    /// @param maxRelayFee Most the caller may be repaid, in wei of the native coin (0 = no repayment).
    function execute(
        bytes32[67] calldata sig,
        uint256 leafIndex,
        bytes32[12] calldata authPath,
        Call[] calldata calls,
        uint256 maxRelayFee,
        uint256 deadline
    ) external nonReentrant {
        uint256 gasStart = gasleft();
        (uint32 ep, bytes32 digest) = _execute(sig, leafIndex, authPath, calls, maxRelayFee, deadline);
        uint256 fee = _payRelayer(msg.sender, gasStart, 0, maxRelayFee);
        emit Executed(ep, leafIndex, msg.sender, digest, calls.length, fee);
    }

    /// @notice The factory's deploy-and-execute path: as execute, but the relayer is the factory's caller and the
    ///         deployment gas the factory measured is repaid too (still capped by maxRelayFee).
    function executeFromFactory(
        address relayer,
        uint256 extraGas,
        bytes32[67] calldata sig,
        uint256 leafIndex,
        bytes32[12] calldata authPath,
        Call[] calldata calls,
        uint256 maxRelayFee,
        uint256 deadline
    ) external nonReentrant {
        uint256 gasStart = gasleft();
        if (msg.sender != FACTORY) revert NotFactory();
        (uint32 ep, bytes32 digest) = _execute(sig, leafIndex, authPath, calls, maxRelayFee, deadline);
        uint256 fee = _payRelayer(relayer, gasStart, extraGas, maxRelayFee);
        emit Executed(ep, leafIndex, relayer, digest, calls.length, fee);
    }

    /// @notice A guardian-tree leaf proposes `newRoot` as the next main root. It may be installed after
    ///         RECOVERY_DELAY with executeRecovery, unless the main tree cancels it (cancelRecovery, setGuardian or
    ///         setRoot) first. A new proposal replaces the old one and restarts the delay.
    function proposeRecovery(
        bytes32[67] calldata sig,
        uint256 leafIndex,
        bytes32[12] calldata authPath,
        bytes32 newRoot,
        uint256 maxRelayFee,
        uint256 deadline
    ) external nonReentrant {
        uint256 gasStart = gasleft();
        bytes32 g = guardianRoot;
        if (g == bytes32(0)) revert NoGuardian();
        if (newRoot == bytes32(0)) revert ZeroRoot();
        if (block.timestamp > deadline) revert Expired();
        if (leafIndex >= LEAVES) revert LeafOutOfRange();
        if (leafIndex < nextGuardianLeaf) revert LeafUsed();
        uint32 gEpoch = guardianEpoch;
        _verify(
            sig,
            recoverDigest(gEpoch, leafIndex, newRoot, maxRelayFee, deadline),
            leafIndex,
            authPath,
            g,
            LeafVerifier.KIND_GUARDIAN,
            gEpoch
        );
        nextGuardianLeaf = uint32(leafIndex + 1);
        pendingRoot = newRoot;
        uint64 readyAt = uint64(block.timestamp + RECOVERY_DELAY);
        recoveryReadyAt = readyAt;
        uint256 fee = _payRelayer(msg.sender, gasStart, 0, maxRelayFee);
        emit GuardianProposed(newRoot, readyAt, leafIndex, msg.sender, fee);
    }

    /// @notice Install the guardian's proposed root once the delay has passed. Anyone may call (the root was signed).
    function executeRecovery() external nonReentrant {
        bytes32 pending = pendingRoot;
        if (pending == bytes32(0)) revert NoPendingRecovery();
        if (block.timestamp < recoveryReadyAt) revert RecoveryNotReady();
        pendingRoot = bytes32(0);
        recoveryReadyAt = 0;
        uint32 ep = _rotate(pending, true);
        emit GuardianExecuted(pending, ep);
    }

    // ------------------------------------------------------------------------------------------------ self-calls

    /// @notice Regrow: install a new main tree. Only through a signed batch. Clears any pending recovery.
    function setRoot(bytes32 newRoot) external onlySelf {
        if (newRoot == bytes32(0)) revert ZeroRoot();
        _clearPending();
        _rotate(newRoot, false);
    }

    /// @notice Set, replace or remove (0) the guardian tree. Only through a signed batch. Clears any pending recovery.
    ///         The new guardian tree must be built for guardian epoch guardianEpoch() + 1.
    function setGuardian(bytes32 newGuardianRoot) external onlySelf {
        _clearPending();
        guardianRoot = newGuardianRoot;
        uint32 gEpoch = guardianEpoch + 1;
        guardianEpoch = gEpoch;
        nextGuardianLeaf = 0;
        emit GuardianSet(newGuardianRoot, gEpoch);
    }

    /// @notice Cancel a pending recovery. Only through a signed batch.
    function cancelRecovery() external onlySelf {
        if (pendingRoot == bytes32(0)) revert NoPendingRecovery();
        _clearPending();
    }

    // ------------------------------------------------------------------------------------------------ views

    /// @notice The digest a main-tree leaf signs for execute.
    function executeDigest(uint256 leafIndex, Call[] calldata calls, uint256 maxRelayFee, uint256 deadline)
        external
        view
        returns (bytes32)
    {
        return _executeDigest(epoch, leafIndex, hashCalls(calls), maxRelayFee, deadline);
    }

    /// @notice The digest a guardian-tree leaf signs for proposeRecovery.
    function recoverDigest(uint32 gEpoch, uint256 leafIndex, bytes32 newRoot, uint256 maxRelayFee, uint256 deadline)
        public
        view
        returns (bytes32)
    {
        return keccak256(
            abi.encode(RECOVER_TAG, block.chainid, address(this), gEpoch, leafIndex, newRoot, maxRelayFee, deadline)
        );
    }

    /// @notice keccak256 of the concatenated per-call hashes keccak256(CALL_TAG, target, value, keccak256(data)).
    function hashCalls(Call[] calldata calls) public pure returns (bytes32) {
        bytes32[] memory hs = new bytes32[](calls.length);
        for (uint256 i; i < calls.length; ++i) {
            Call calldata c = calls[i];
            hs[i] = keccak256(abi.encode(CALL_TAG, c.target, c.value, keccak256(c.data)));
        }
        return keccak256(abi.encodePacked(hs));
    }

    // ------------------------------------------------------------------------------------------------ token hooks

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return IERC721Receiver.onERC721Received.selector;
    }

    function onERC1155Received(address, address, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        return IERC1155Receiver.onERC1155Received.selector;
    }

    function onERC1155BatchReceived(address, address, uint256[] calldata, uint256[] calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        return IERC1155Receiver.onERC1155BatchReceived.selector;
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IERC165).interfaceId || id == type(IERC1155Receiver).interfaceId
            || id == type(IERC721Receiver).interfaceId;
    }

    // ------------------------------------------------------------------------------------------------ internals

    function _executeDigest(uint32 ep, uint256 leafIndex, bytes32 callsHash, uint256 maxRelayFee, uint256 deadline)
        internal
        view
        returns (bytes32)
    {
        return keccak256(
            abi.encode(EXECUTE_TAG, block.chainid, address(this), ep, leafIndex, callsHash, maxRelayFee, deadline)
        );
    }

    function _execute(
        bytes32[67] calldata sig,
        uint256 leafIndex,
        bytes32[12] calldata authPath,
        Call[] calldata calls,
        uint256 maxRelayFee,
        uint256 deadline
    ) private returns (uint32 ep, bytes32 digest) {
        if (block.timestamp > deadline) revert Expired();
        if (leafIndex >= LEAVES) revert LeafOutOfRange();
        bool reserved = leafIndex >= RESERVED_START;
        if (leafIndex < (reserved ? nextReserved : nextLeaf)) revert LeafUsed();

        ep = epoch;
        digest = _executeDigest(ep, leafIndex, hashCalls(calls), maxRelayFee, deadline);
        _verify(sig, digest, leafIndex, authPath, root, LeafVerifier.KIND_MAIN, ep);

        // Effects before any call: the leaf is spent even if a later call regrows the tree.
        if (reserved) nextReserved = uint32(leafIndex + 1);
        else nextLeaf = uint32(leafIndex + 1);

        for (uint256 i; i < calls.length; ++i) {
            Call calldata c = calls[i];
            if (reserved) _checkReservedCall(c);
            _call(c.target, c.value, c.data);
        }
    }

    /// @dev Reverts unless `sig` signs `digest` with leaf `leafIndex` of the tree (kind, epoch) whose root is `treeRoot`.
    function _verify(
        bytes32[67] calldata sig,
        bytes32 digest,
        uint256 leafIndex,
        bytes32[12] calldata authPath,
        bytes32 treeRoot,
        uint256 kind,
        uint256 ep
    ) private view {
        bytes32 seed = pubSeed;
        bytes32 leaf = LeafVerifier.leafFromSig(sig, digest, seed, kind, ep, leafIndex);
        if (LeafVerifier.rootFromPath(leaf, leafIndex, authPath, seed, kind, ep) != treeRoot) revert BadSignature();
    }

    /// @dev A reserved leaf may only call the vault's own setRoot, setGuardian or cancelRecovery, without value.
    function _checkReservedCall(Call calldata c) private view {
        if (c.target != address(this) || c.value != 0 || c.data.length < 4) revert ReservedLeafCall();
        bytes4 sel = bytes4(c.data[:4]);
        if (sel != this.setRoot.selector && sel != this.setGuardian.selector && sel != this.cancelRecovery.selector) {
            revert ReservedLeafCall();
        }
    }

    function _call(address target, uint256 value, bytes calldata data) private {
        assembly ("memory-safe") {
            let m := mload(0x40)
            calldatacopy(m, data.offset, data.length)
            if iszero(call(gas(), target, value, m, data.length, 0, 0)) {
                returndatacopy(m, 0, returndatasize())
                revert(m, returndatasize())
            }
        }
    }

    function _payRelayer(address relayer, uint256 gasStart, uint256 extraGas, uint256 maxRelayFee)
        private
        returns (uint256 fee)
    {
        if (maxRelayFee == 0) return 0;
        uint256 used = gasStart - gasleft() + RELAY_OVERHEAD_GAS + 16 * msg.data.length + extraGas;
        fee = used * tx.gasprice;
        if (fee > maxRelayFee) fee = maxRelayFee;
        if (fee == 0) return 0;
        (bool ok,) = relayer.call{value: fee}("");
        if (!ok) revert RelayFeeUnpaid();
    }

    function _rotate(bytes32 newRoot, bool byGuardian) private returns (uint32 ep) {
        bytes32 old = root;
        root = newRoot;
        ep = epoch + 1;
        epoch = ep;
        nextLeaf = 0;
        nextReserved = uint32(RESERVED_START);
        emit RootRotated(old, newRoot, ep, byGuardian);
    }

    function _clearPending() private {
        bytes32 pending = pendingRoot;
        if (pending != bytes32(0)) {
            pendingRoot = bytes32(0);
            recoveryReadyAt = 0;
            emit GuardianCancelled(pending);
        }
    }
}
