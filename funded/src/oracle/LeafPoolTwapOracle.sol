// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {IPriceSource} from "../interfaces/IPriceSource.sol";
import {ISpotReader} from "../interfaces/ISpotReader.sol";
import {TickQuote} from "../libraries/TickQuote.sol";

/// @title LeafPoolTwapOracle
/// @notice A time-weighted average price over a Uniswap v4 or PancakeSwap Infinity CL pool, which have no built-in
///         oracle. Keepers (anyone) call `poke` to record the pool's tick; the average is taken over the feed's window
///         (7 days for stake). Two guards against a pumped pool:
///         - a tick recorded at time t only counts from t onwards, so a price pushed and poked inside one block
///           weighs `seconds until the next poke / window`;
///         - each poke may move the recorded tick by at most `maxTickMove` from the last one (a truncated oracle):
///           pushing the price 100x for one block moves the record only by `maxTickMove`.
///         Every read reverts while the feed is younger than its window or has gone stale: never a silent spot price.
contract LeafPoolTwapOracle is IPriceSource, Ownable2Step {
    struct Feed {
        ISpotReader reader; // v4 or Infinity spot reader
        bytes32 poolId;
        bool tokenIsCurrency0; // the priced token's side of the pool; the other side is the base currency
        int24 maxTickMove; // per poke
        uint32 window; // averaging window, seconds
        uint32 maxStale; // max seconds since the last poke for a read to be served
    }

    struct Observation {
        uint32 time;
        int24 tick; // the recorded (clamped) tick, in force from `time` until the next observation
        int64 tickCumulative; // sum of tick * seconds up to `time`
    }

    mapping(address token => Feed) public feeds;
    mapping(address token => Observation[]) internal _obs;

    event FeedSet(address indexed token, address reader, bytes32 poolId, bool tokenIsCurrency0, int24 maxTickMove, uint32 window, uint32 maxStale);
    event Poked(address indexed token, int24 spotTick, int24 recordedTick);

    error NoFeed(address token);
    error BadFeed();
    error NotEnoughHistory(uint256 have, uint256 need);
    error Stale(uint256 age);

    constructor(address owner_) Ownable(owner_) {}

    /// @notice Sets (or replaces) the pool a token is priced on. Replacing a feed restarts its history: the new
    ///         feed serves no price until a full window has passed.
    function setFeed(address token, Feed calldata f) external onlyOwner {
        if (address(f.reader) == address(0) || f.window == 0 || f.maxTickMove <= 0 || f.maxStale == 0) revert BadFeed();
        feeds[token] = f;
        delete _obs[token];
        int24 t = f.reader.spotTick(f.poolId);
        _obs[token].push(Observation(uint32(block.timestamp), t, 0));
        emit FeedSet(token, address(f.reader), f.poolId, f.tokenIsCurrency0, f.maxTickMove, f.window, f.maxStale);
        emit Poked(token, t, t);
    }

    /// @notice Records the pool's current tick (clamped). At most one record per second.
    function poke(address token) public {
        Feed memory f = feeds[token];
        if (address(f.reader) == address(0)) revert NoFeed(token);
        Observation[] storage o = _obs[token];
        Observation memory last = o[o.length - 1];
        if (last.time == block.timestamp) return;
        int24 spot = f.reader.spotTick(f.poolId);
        int24 rec = spot;
        if (spot > last.tick + f.maxTickMove) rec = last.tick + f.maxTickMove;
        else if (spot < last.tick - f.maxTickMove) rec = last.tick - f.maxTickMove;
        if (rec > TickMath.MAX_TICK) rec = TickMath.MAX_TICK;
        if (rec < TickMath.MIN_TICK) rec = TickMath.MIN_TICK;
        int64 cum = last.tickCumulative + int64(last.tick) * int64(uint64(block.timestamp - last.time));
        o.push(Observation(uint32(block.timestamp), rec, cum));
        emit Poked(token, spot, rec);
    }

    function pokeMany(address[] calldata tokens) external {
        for (uint256 i; i < tokens.length; i++) poke(tokens[i]);
    }

    function observationCount(address token) external view returns (uint256) {
        return _obs[token].length;
    }

    function observation(address token, uint256 i) external view returns (Observation memory) {
        return _obs[token][i];
    }

    /// @notice The arithmetic-mean tick over the feed's window ending now.
    function meanTick(address token) public view returns (int24) {
        Feed memory f = feeds[token];
        if (address(f.reader) == address(0)) revert NoFeed(token);
        return _meanTick(token, f.window, f.maxStale);
    }

    function _meanTick(address token, uint32 window, uint32 maxStale) internal view returns (int24) {
        Observation[] storage o = _obs[token];
        Observation memory first = o[0];
        Observation memory last = o[o.length - 1];
        uint256 age = block.timestamp - last.time;
        if (age > maxStale) revert Stale(age);
        uint256 target = block.timestamp - window;
        if (block.timestamp < window || first.time > target) {
            revert NotEnoughHistory(block.timestamp - first.time, window);
        }
        int64 cumNow = last.tickCumulative + int64(last.tick) * int64(uint64(age));
        // last observation with time <= target
        uint256 lo = 0;
        uint256 hi = o.length - 1;
        while (lo < hi) {
            uint256 mid = (lo + hi + 1) / 2;
            if (o[mid].time <= target) lo = mid;
            else hi = mid - 1;
        }
        Observation memory at = o[lo];
        int64 cumThen = at.tickCumulative + int64(at.tick) * int64(uint64(target - at.time));
        int64 delta = cumNow - cumThen;
        int64 mean = delta / int64(uint64(window));
        if (delta < 0 && delta % int64(uint64(window)) != 0) mean--; // round toward negative infinity
        return int24(mean);
    }

    /// @inheritdoc IPriceSource
    function toBase(address token, uint256 amount) external view returns (uint256) {
        Feed memory f = feeds[token];
        if (address(f.reader) == address(0)) revert NoFeed(token);
        return TickQuote.quote(_meanTick(token, f.window, f.maxStale), amount, f.tokenIsCurrency0);
    }

    /// @inheritdoc IPriceSource
    function fromBase(address token, uint256 baseAmount) external view returns (uint256) {
        Feed memory f = feeds[token];
        if (address(f.reader) == address(0)) revert NoFeed(token);
        return TickQuote.quote(_meanTick(token, f.window, f.maxStale), baseAmount, !f.tokenIsCurrency0);
    }
}
