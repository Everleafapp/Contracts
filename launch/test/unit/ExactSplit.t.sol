// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Currency} from "@dex/Dex.sol";
import {BaseTest} from "../utils/BaseTest.sol";
import {LeafFactory} from "../../src/LeafFactory.sol";
import {LaunchType} from "../../src/interfaces/ILeafLaunchpad.sol";
import {MockERC20} from "../utils/MockTokens.sol";

/// @notice Every tier, every launch type, all four swap modes, to the unit: the trader pays the tier on the gross quote
///         leg; the coin gets 50% of the tax, the hot wallet 20%, the platform wallet the rest; the coin's part goes by launch type (half of it
///         to the creator on Repo and Fork), and nothing is lost to rounding. Burn, whose part never reaches the
///         vault, is checked in LaunchTypes.t.sol.
contract ExactSplitTest is BaseTest {
    uint16[5] internal tiers = [125, 225, 325, 425, 575];

    struct Before {
        uint256 claims;
        uint256 owed;
        uint256 platform;
        uint256 creatorHalf;
        uint256 coin;
        uint256 hot;
    }

    function _snap(address token) internal view returns (Before memory b) {
        Currency q = vault.quoteOf(token);
        b = Before(
            _vaultClaims(q),
            vault.totalOwed(q),
            vault.platformOwed(token),
            vault.creatorOwed(token),
            vault.coinOwed(token),
            vault.hotOwed(token)
        );
    }

    /// @dev Checks the split of the swap since `b`. `gross` is the swap's gross quote leg.
    function _check(address token, Before memory b, LaunchType t, uint24 rate, uint256 gross, string memory label) internal view {
        Before memory a = _snap(token);
        uint256 fee = a.claims - b.claims;
        uint256 platformDelta = a.platform - b.platform;
        uint256 halfDelta = a.creatorHalf - b.creatorHalf;
        uint256 coinDelta = a.coin - b.coin;
        assertEq(a.owed - b.owed, fee, label);
        assertEq(platformDelta + halfDelta + coinDelta + (a.hot - b.hot), fee, "every unit booked");
        // The tax is the rate of the gross leg, rounded up.
        assertLe(fee, (gross * rate) / 1_000_000 + 1, label);
        assertGe(fee, (gross * rate) / 1_000_000, label);
        uint256 coin = _coinPart(fee, rate, rate);
        assertEq(a.hot - b.hot, _hotPart(fee, rate, rate), "the hot wallet gets 20% of the tier");
        assertEq(platformDelta, fee - coin - (a.hot - b.hot), "the platform takes the rest of the tax");
        assertApproxEqAbs(coin, gross * (uint256(rate) * 5 / 10) / 1_000_000, 1, "the coin gets 50% of the tier");
        uint256 half = t == LaunchType.Repo || t == LaunchType.Fork ? coin / 2 : 0;
        assertApproxEqAbs(halfDelta, half, 1, "the creator's half on Repo and Fork, otherwise nothing");
        assertEq(coinDelta + halfDelta, coin, "the coin's part");
    }

    function _options(LaunchType t) internal returns (LeafFactory.LaunchOptions memory o) {
        return _optionsFor(t);
    }

    /// @dev A sell's gross quote leg: what the trader got plus the tax.
    function _soldGross(address token, address trader, uint256 q0, Before memory b) internal view returns (uint256) {
        return _quoteBalance(token, trader) - q0 + (_vaultClaims(vault.quoteOf(token)) - b.claims);
    }

    /// @dev Runs all four modes on `token` and checks each.
    function _allFourModes(address token, LaunchType t, uint24 rate, uint256 unit) internal {
        address trader = traders[3];
        _fundQuote(token, trader, 100 * unit);

        // Exact-in buy: gross is the input.
        Before memory b = _snap(token);
        uint256 tokens = _buy(trader, token, unit);
        _check(token, b, t, rate, unit, "exact-in buy");

        // Exact-out buy: gross is what the trader paid.
        b = _snap(token);
        uint256 q0 = _quoteBalance(token, trader);
        _buyExactOut(trader, token, tokens / 2, 10 * unit);
        _check(token, b, t, rate, q0 - _quoteBalance(token, trader), "exact-out buy");

        // Exact-in sell: gross is what the trader got plus the tax.
        b = _snap(token);
        q0 = _quoteBalance(token, trader);
        _sell(trader, token, tokens / 2);
        _check(token, b, t, rate, _soldGross(token, trader, q0, b), "exact-in sell");

        // Exact-out sell: gross is what the trader got plus the tax.
        b = _snap(token);
        q0 = _quoteBalance(token, trader);
        _sellExactOut(trader, token, unit / 10);
        assertEq(_quoteBalance(token, trader) - q0, unit / 10, "exact output");
        _check(token, b, t, rate, _soldGross(token, trader, q0, b), "exact-out sell");

        Currency q = vault.quoteOf(token);
        assertEq(_vaultClaims(q), vault.totalOwed(q), "claims == owed");
        assertEq(
            vault.tokenOwed(token),
            vault.coinOwed(token) + vault.creatorOwed(token) + vault.platformOwed(token) + vault.hotOwed(token)
        );
    }

    function test_split_everyTierEveryTypeNative() public {
        for (uint256 i; i < tiers.length; ++i) {
            for (uint8 t; t < 15; ++t) {
                if (LaunchType(t) == LaunchType.Burn) continue;
                address token = _launchOpts(creator, tiers[i], 0, _options(LaunchType(t)));
                _skipSniperWindow(token);
                _allFourModes(token, LaunchType(t), uint24(tiers[i]) * 100, 1 ether);
            }
        }
    }

    function test_split_everyTypeErc20Quotes() public {
        MockERC20 q18 = _listedQuote("Q18", 18, 1, 1_000_000);
        MockERC20 q6 = _listedQuote("Q6", 6, 1, 1_000_000);
        for (uint8 t; t < 15; ++t) {
            // Burn is checked in LaunchTypes.t.sol; a Fork's parent here is native-paired.
            if (LaunchType(t) == LaunchType.Burn || LaunchType(t) == LaunchType.Fork) continue;
            for (uint256 d; d < 2; ++d) {
                MockERC20 q = d == 0 ? q18 : q6;
                uint256 unit = 10 ** q.decimals();
                LeafFactory.LaunchOptions memory o = _options(LaunchType(t));
                LeafFactory.LaunchParams memory p = _paramsQ(address(q), 575, 4 * unit, 0, 0);
                p.options = o;
                uint256 pull = factory.quoteProbeAmount(address(q));
                deal(address(q), creator, pull);
                vm.startPrank(creator);
                IERC20(address(q)).approve(address(factory), pull);
                address token = factory.launch(p);
                vm.stopPrank();
                _skipSniperWindow(token);
                _allFourModes(token, LaunchType(t), 57_500, unit);
            }
        }
    }

    function testFuzz_split_oneBuyOneSell(uint8 tierIndex, uint8 typeIndex, uint96 amount) public {
        uint16 tax = tiers[tierIndex % 5];
        LaunchType t = LaunchType(typeIndex % 15);
        if (t == LaunchType.Burn) t = LaunchType.Creator;
        uint256 gross = bound(amount, 1e6, 50 ether);
        address token = _launchOpts(creator, tax, 0, _options(t));
        _skipSniperWindow(token);
        vm.deal(traders[0], gross);
        Before memory b = _snap(token);
        uint256 tokens = _buy(traders[0], token, gross);
        _check(token, b, t, uint24(tax) * 100, gross, "fuzz buy");
        b = _snap(token);
        uint256 q0 = traders[0].balance;
        _sell(traders[0], token, tokens);
        _check(token, b, t, uint24(tax) * 100, traders[0].balance - q0 + (_vaultClaims() - b.claims), "fuzz sell");
    }

    /// @notice The first buy splits the same way, at the tier.
    function test_split_firstBuy() public {
        Before memory b = _snap(address(0));
        vm.prank(creator);
        address token = factory.launch{value: 0.01 ether}(_params(225, TARGET, 0));
        Before memory a = _snap(token);
        uint256 fee = a.claims - b.claims;
        assertEq(fee, _feeOnInput(0.01 ether, 22_500));
        uint256 coin = _coinPart(fee, 22_500, 22_500);
        uint256 hotPart = _hotPart(fee, 22_500, 22_500);
        assertEq(vault.platformOwed(token), fee - coin - hotPart);
        assertEq(vault.hotOwed(token), hotPart);
        assertEq(vault.coinOwed(token), coin);
    }
}
