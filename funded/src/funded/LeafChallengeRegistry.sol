// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title LeafChallengeRegistry
/// @notice Agent trading challenges. An owner enters a tier (paying its fee), the agent trades for the window, the
///         platform attester reads every trade from chain data and signs the result (EIP-712), and anyone posts that
///         signed result here. A passed challenge is what the funded-account factory consumes to open an account.
///         Anti-sybil: the attester binds each wallet to an owner id (one per person / wallet cluster) when it signs
///         the entry, and an owner id can have one active challenge at a time.
contract LeafChallengeRegistry is Ownable2Step, EIP712, ReentrancyGuard {
    using SafeERC20 for IERC20;

    struct Tier {
        uint16 targetBps; // profit target, e.g. 800 = +8 %
        uint16 maxDrawdownBps; // e.g. 500
        uint16 dailyLossBps; // e.g. 300
        uint32 minTrades; // e.g. 20
        uint32 minDays; // e.g. 7
        uint128 accountSize; // funded account size on pass, base-currency units
        uint128 fee; // entry fee in feeToken units
        bool active;
    }

    enum Status {
        None,
        Active,
        Passed,
        Failed,
        Used
    }

    struct Challenge {
        bytes32 ownerId;
        address wallet; // the owner's wallet: entry payer, payout address later
        address agent; // the agent's trading key
        uint32 tierId;
        uint64 startedAt;
        Status status;
    }

    struct Result {
        uint256 challengeId;
        bool passed;
        int32 returnBps;
        uint16 maxDrawdownBps;
        uint16 worstDayBps;
        uint32 trades;
        uint32 activeDays;
        bytes32 tradesRoot; // commitment to the trade list the attester read (for the leaderboard / proofs)
    }

    bytes32 public constant ENTRY_TYPEHASH = keccak256(
        "Entry(address wallet,bytes32 ownerId,uint32 tierId,address agent,uint256 nonce,uint256 deadline)"
    );
    bytes32 public constant RESULT_TYPEHASH = keccak256(
        "Result(uint256 challengeId,bool passed,int32 returnBps,uint16 maxDrawdownBps,uint16 worstDayBps,uint32 trades,uint32 activeDays,bytes32 tradesRoot)"
    );

    address public attester;
    address public treasury;
    IERC20 public feeToken; // address(0) = the chain's native coin
    address public factory; // may consume passes

    mapping(uint32 => Tier) public tiers;
    mapping(uint256 => Challenge) public challenges;
    mapping(uint256 => Result) public results;
    mapping(bytes32 ownerId => uint256) public activeChallengeOf; // 0 = none
    mapping(address wallet => uint256) public activeChallengeOfWallet;
    mapping(address wallet => uint256) public entryNonce;
    uint256 public nextChallengeId = 1;

    event TierSet(uint32 indexed tierId, Tier tier);
    event AttesterSet(address attester);
    event TreasurySet(address treasury);
    event FeeTokenSet(address token);
    event FactorySet(address factory);
    event ChallengeEntered(uint256 indexed challengeId, bytes32 indexed ownerId, address indexed wallet, address agent, uint32 tierId, uint256 fee);
    event ResultPosted(uint256 indexed challengeId, bool passed, int32 returnBps, uint16 maxDrawdownBps, uint16 worstDayBps, uint32 trades, uint32 activeDays, bytes32 tradesRoot);
    event PassUsed(uint256 indexed challengeId, address indexed by);

    error TierInactive(uint32 tierId);
    error BadTier();
    error ZeroAddress();
    error Expired();
    error BadSignature();
    error AlreadyActive(uint256 challengeId);
    error NotActive(uint256 challengeId);
    error RulesNotMet();
    error TooEarly(uint256 endsAt);
    error WrongFee(uint256 sent, uint256 fee);
    error NotFactory();
    error NotPassed(uint256 challengeId);

    constructor(address owner_, address attester_, address treasury_, address feeToken_)
        Ownable(owner_)
        EIP712("Everleaf Challenges", "1")
    {
        if (attester_ == address(0) || treasury_ == address(0)) revert ZeroAddress();
        attester = attester_;
        treasury = treasury_;
        feeToken = IERC20(feeToken_);
    }

    // ---------------------------------------------------------------- admin

    function setTier(uint32 tierId, Tier calldata t) external onlyOwner {
        if (t.active && (t.maxDrawdownBps == 0 || t.maxDrawdownBps > 10_000 || t.dailyLossBps == 0 || t.dailyLossBps > 10_000 || t.accountSize == 0)) {
            revert BadTier();
        }
        tiers[tierId] = t;
        emit TierSet(tierId, t);
    }

    function setAttester(address a) external onlyOwner {
        if (a == address(0)) revert ZeroAddress();
        attester = a;
        emit AttesterSet(a);
    }

    function setTreasury(address t) external onlyOwner {
        if (t == address(0)) revert ZeroAddress();
        treasury = t;
        emit TreasurySet(t);
    }

    function setFeeToken(address t) external onlyOwner {
        feeToken = IERC20(t);
        emit FeeTokenSet(t);
    }

    function setFactory(address f) external onlyOwner {
        factory = f;
        emit FactorySet(f);
    }

    // ---------------------------------------------------------------- entry

    function entryDigest(address wallet, bytes32 ownerId, uint32 tierId, address agent, uint256 nonce, uint256 deadline)
        public
        view
        returns (bytes32)
    {
        return _hashTypedDataV4(keccak256(abi.encode(ENTRY_TYPEHASH, wallet, ownerId, tierId, agent, nonce, deadline)));
    }

    /// @notice Enter a challenge. `sig` is the attester's EIP-712 signature binding msg.sender to `ownerId`.
    function enter(uint32 tierId, bytes32 ownerId, address agent, uint256 deadline, bytes calldata sig)
        external
        payable
        nonReentrant
        returns (uint256 id)
    {
        Tier memory t = tiers[tierId];
        if (!t.active) revert TierInactive(tierId);
        if (block.timestamp > deadline) revert Expired();
        if (agent == address(0) || ownerId == bytes32(0)) revert ZeroAddress();
        uint256 nonce = entryNonce[msg.sender];
        if (ECDSA.recover(entryDigest(msg.sender, ownerId, tierId, agent, nonce, deadline), sig) != attester) {
            revert BadSignature();
        }
        entryNonce[msg.sender] = nonce + 1;
        if (activeChallengeOf[ownerId] != 0) revert AlreadyActive(activeChallengeOf[ownerId]);
        if (activeChallengeOfWallet[msg.sender] != 0) revert AlreadyActive(activeChallengeOfWallet[msg.sender]);

        id = nextChallengeId++;
        challenges[id] = Challenge(ownerId, msg.sender, agent, tierId, uint64(block.timestamp), Status.Active);
        activeChallengeOf[ownerId] = id;
        activeChallengeOfWallet[msg.sender] = id;

        if (address(feeToken) == address(0)) {
            if (msg.value != t.fee) revert WrongFee(msg.value, t.fee);
            if (t.fee != 0) {
                (bool ok,) = treasury.call{value: t.fee}("");
                require(ok, "fee transfer failed");
            }
        } else {
            if (msg.value != 0) revert WrongFee(msg.value, 0);
            if (t.fee != 0) feeToken.safeTransferFrom(msg.sender, treasury, t.fee);
        }
        emit ChallengeEntered(id, ownerId, msg.sender, agent, tierId, t.fee);
    }

    // ---------------------------------------------------------------- result

    function resultDigest(Result calldata r) public view returns (bytes32) {
        return _hashTypedDataV4(
            keccak256(
                abi.encode(
                    RESULT_TYPEHASH,
                    r.challengeId,
                    r.passed,
                    r.returnBps,
                    r.maxDrawdownBps,
                    r.worstDayBps,
                    r.trades,
                    r.activeDays,
                    r.tradesRoot
                )
            )
        );
    }

    /// @notice Posts the attester-signed result. Anyone may submit it; each challenge takes exactly one result.
    ///         A "passed" result must also meet the tier's rules as stated in the result itself.
    function postResult(Result calldata r, bytes calldata sig) external {
        Challenge storage c = challenges[r.challengeId];
        if (c.status != Status.Active) revert NotActive(r.challengeId);
        if (ECDSA.recover(resultDigest(r), sig) != attester) revert BadSignature();
        Tier memory t = tiers[c.tierId];
        if (r.passed) {
            uint256 endsAt = uint256(c.startedAt) + uint256(t.minDays) * 1 days;
            if (block.timestamp < endsAt) revert TooEarly(endsAt);
            if (
                r.returnBps < int32(uint32(t.targetBps)) || r.maxDrawdownBps > t.maxDrawdownBps
                    || r.worstDayBps > t.dailyLossBps || r.trades < t.minTrades || r.activeDays < t.minDays
            ) revert RulesNotMet();
            c.status = Status.Passed;
        } else {
            c.status = Status.Failed;
        }
        results[r.challengeId] = r;
        delete activeChallengeOf[c.ownerId];
        delete activeChallengeOfWallet[c.wallet];
        emit ResultPosted(r.challengeId, r.passed, r.returnBps, r.maxDrawdownBps, r.worstDayBps, r.trades, r.activeDays, r.tradesRoot);
    }

    /// @notice The factory turns a pass into a funded account, once.
    function consumePass(uint256 id) external returns (Challenge memory c, Tier memory t) {
        if (msg.sender != factory || factory == address(0)) revert NotFactory();
        c = challenges[id];
        if (c.status != Status.Passed) revert NotPassed(id);
        challenges[id].status = Status.Used;
        t = tiers[c.tierId];
        emit PassUsed(id, msg.sender);
    }

    function domainSeparator() external view returns (bytes32) {
        return _domainSeparatorV4();
    }
}
