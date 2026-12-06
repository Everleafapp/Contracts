// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Currency, DexBase} from "@dex/Dex.sol";
import {BaseTest} from "../utils/BaseTest.sol";
import {MockERC20} from "../utils/MockTokens.sol";
import {LeafFeeVault} from "../../src/LeafFeeVault.sol";
import {LeafFactory} from "../../src/LeafFactory.sol";
import {LeafHook} from "../../src/LeafHook.sol";
import {LeafLocker} from "../../src/LeafLocker.sol";
import {LaunchType, TeamShare} from "../../src/interfaces/ILeafLaunchpad.sol";

/// @notice The launch types and the five tiers: the coin gets 50% of its tier, the hot wallet 20%, the platform wallet the rest,
///         and the coin's part goes by type. Direct types pay fixed wallets; Burn burns inside the trade; pot types
///         are paid out or spent by the distributor under each type's rule, with a nonce.
contract LaunchTypesTest is BaseTest {
    uint16[5] internal tiers = [125, 225, 325, 425, 575];

    event Paid(address indexed token, LeafFeeVault.Role indexed role, address indexed to, uint256 amount);
    event AutoBurned(address indexed token, uint256 quoteSpent, uint256 tokensBurned);
    event BeneficiarySet(address indexed token, LaunchType indexed launchType, address beneficiary, bytes32 ref);
    event CashbackCredited(address indexed token, address indexed trader, uint256 indexed nonce, uint256 amount);

    function _allTypes() internal pure returns (LaunchType[15] memory all) {
        for (uint256 i; i < 15; ++i) {
            all[i] = LaunchType(i);
        }
    }

    function _isSplit(LaunchType t) internal pure returns (bool) {
        return t == LaunchType.Repo || t == LaunchType.Fork;
    }

    /// @dev One buy of 1 native coin after the sniper window. Returns what reached the vault: the whole fee, or on a
    ///      Burn coin the platform's and the hot wallet's parts.
    function _trade(address token) internal returns (uint256 fee) {
        _skipSniperWindow(token);
        uint256 c0 = _vaultClaims();
        _buy(traders[0], token, 1 ether);
        fee = _vaultClaims() - c0;
    }

    function _assertBooks() internal view {
        assertEq(_vaultClaims(), vault.totalOwed(NATIVE), "claims == owed");
        assertEq(_dexClaimOf(address(locker), NATIVE), 0, "the locker holds no claims");
        assertEq(_dexClaimOf(address(hook), NATIVE), 0, "the hook holds no claims");
    }

    function _launchType(LaunchType t, uint16 tier) internal returns (address token) {
        token = _launchOpts(creator, tier, 0, _optionsFor(t));
    }

    function _payList(address a, uint256 amount) internal pure returns (address[] memory to, uint256[] memory amt) {
        to = new address[](1);
        amt = new uint256[](1);
        to[0] = a;
        amt[0] = amount;
    }

    function _payMany(string memory tag, uint256 n, uint256 each)
        internal
        returns (address[] memory to, uint256[] memory amt)
    {
        to = new address[](n);
        amt = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            to[i] = makeAddr(string.concat("payee", tag, "-", vm.toString(i)));
            amt[i] = each;
        }
    }

    // ---------------------------------------------------------------------
    // The split: all fifteen types at every tier
    // ---------------------------------------------------------------------

    function test_everyType_everyTier_split() public {
        LaunchType[15] memory all = _allTypes();
        for (uint256 t; t < all.length; ++t) {
            for (uint256 i; i < tiers.length; ++i) {
                address token = _launchType(all[t], tiers[i]);
                assertEq(uint8(vault.launchTypeOf(token)), uint8(all[t]), "the type is stored");
                assertEq(hook.getConfig(token).taxFee, uint24(tiers[i]) * 100, "the tier is locked in the hook");
                uint256 supply = IERC20(token).totalSupply();
                uint256 fee = _trade(token);
                uint256 coin = uint256(tiers[i]) * 5e13;
                assertEq(vault.platformOwed(token), uint256(tiers[i]) * 3e13, "platform: 30% of the tier");
                assertEq(vault.hotOwed(token), uint256(tiers[i]) * 2e13, "hot wallet: 20% of the tier");
                if (all[t] == LaunchType.Burn) {
                    assertEq(fee, uint256(tiers[i]) * 5e13, "only the platform and hot parts reach the vault");
                    assertEq(vault.coinOwed(token), 0, "nothing held");
                    assertLt(IERC20(token).totalSupply(), supply, "the coin's part burned supply");
                } else if (_isSplit(all[t])) {
                    assertEq(fee, uint256(tiers[i]) * 1e14, "the tier of the trade");
                    assertEq(vault.creatorOwed(token), coin / 2, "creator: half");
                    assertEq(vault.coinOwed(token), coin - coin / 2, "pot: the other half");
                    assertEq(IERC20(token).totalSupply(), supply, "no burn");
                } else {
                    assertEq(fee, uint256(tiers[i]) * 1e14, "the tier of the trade");
                    assertEq(vault.coinOwed(token), coin, "the coin: 50% of the tier");
                    assertEq(vault.creatorOwed(token), 0);
                    assertEq(IERC20(token).totalSupply(), supply, "no burn");
                }
                if (all[t] == LaunchType.Team) assertEq(vault.teamAccrued(token), coin);
                _assertBooks();
            }
        }
    }

    /// @notice Whatever the fee, type and tier, every unit is booked or handed back for the burn, and 50% is the coin's.
    function testFuzz_everyTypeEveryTier_booksEveryUnit(uint128 fee, uint8 typeSeed, uint8 tierSeed) public {
        LaunchType t = LaunchType(typeSeed % 15);
        uint16 tier = tiers[tierSeed % 5];
        address token = _launchType(t, tier);
        uint256 owedBefore = vault.totalOwed(NATIVE);
        uint24 rate = uint24(tier) * 100;
        vm.prank(address(hook));
        uint256 burnQuote = vault.credit(token, NATIVE, fee, rate);
        uint256 coin = _coinPart(fee, rate, rate);
        uint256 hotPart = _hotPart(fee, rate, rate);
        assertEq(vault.hotOwed(token), hotPart, "hot: 20% of the tier");
        assertEq(vault.platformOwed(token), uint256(fee) - coin - hotPart, "platform: the rest");
        if (t == LaunchType.Burn) {
            assertEq(burnQuote, coin, "the hook keeps the coin's part");
            assertEq(vault.tokenOwed(token), uint256(fee) - coin);
            assertEq(vault.totalOwed(NATIVE) - owedBefore, uint256(fee) - coin);
        } else {
            assertEq(burnQuote, 0);
            assertEq(vault.coinOwed(token) + vault.creatorOwed(token), coin, "the coin's part");
            assertEq(vault.tokenOwed(token), fee, "every unit booked");
            assertEq(vault.totalOwed(NATIVE) - owedBefore, fee);
        }
    }

    /// @notice In the sniper window the coin still gets only 50% of its tier and the hot wallet 20%: what the fee adds
    ///         goes to the platform.
    function test_sniperFee_theExcessGoesToThePlatform() public {
        address token = _launchOpts(creator, TAX, 0, _typed(LaunchType.Creator));
        uint256 c0 = _vaultClaims();
        _buy(sniper, token, 1 ether);
        assertEq(_vaultClaims() - c0, 0.9 ether, "90% at launch");
        assertEq(vault.platformOwed(token), 0.87025 ether, "90% less the coin's 2.125% and the hot wallet's 0.85%");
        assertEq(vault.coinOwed(token), 0.02125 ether, "50% of 4.25%");
        assertEq(vault.hotOwed(token), 0.0085 ether, "20% of 4.25%");
    }

    function test_defaults_creatorTypeLowestTier() public {
        vm.prank(creator);
        address token = factory.launch(_params(0, 4 ether, 0));
        assertEq(uint8(vault.launchTypeOf(token)), uint8(LaunchType.Creator));
        assertEq(hook.getConfig(token).taxFee, 12_500, "1.25%");
        assertEq(_trade(token), 125e14);
    }

    function test_revert_taxOutsideTheTiers() public {
        uint16[6] memory bad = [1, 124, 126, 500, 574, 1000];
        for (uint256 i; i < bad.length; ++i) {
            LeafFactory.LaunchParams memory p = _params(bad[i], 4 ether, 0);
            vm.prank(creator);
            vm.expectRevert(LeafFactory.InvalidTax.selector);
            factory.launch(p);
        }
        vm.prank(address(locker));
        vm.expectRevert(LeafHook.InvalidFee.selector);
        hook.register(address(7), _reg(50_000, 1, 1));
    }

    // ---------------------------------------------------------------------
    // Launch terms per type
    // ---------------------------------------------------------------------

    function _revertsLaunch(LeafFactory.LaunchOptions memory o) internal {
        LeafFactory.LaunchParams memory p = _params(TAX, 4 ether, 0);
        p.options = o;
        vm.prank(creator);
        vm.expectRevert(LeafFactory.InvalidOptions.selector);
        factory.launch(p);
    }

    function test_launchTerms_eachTypeTakesOnlyItsOwn() public {
        LaunchType[15] memory all = _allTypes();
        for (uint256 i; i < all.length; ++i) {
            LaunchType t = all[i];
            LeafFactory.LaunchOptions memory o = _optionsFor(t);
            bool takesWallet = t == LaunchType.Treasury || t == LaunchType.Cause || t == LaunchType.Fork;
            bool takesRef = t == LaunchType.Person || t == LaunchType.Repo;
            if (takesWallet) {
                o.beneficiary = address(0);
                _revertsLaunch(o);
            } else {
                o.beneficiary = makeAddr("stray");
                _revertsLaunch(o);
            }
            o = _optionsFor(t);
            o.ref = takesRef ? bytes32(0) : keccak256("stray");
            _revertsLaunch(o);
            if (t != LaunchType.Team) {
                o = _optionsFor(t);
                o.team = new TeamShare[](2);
                o.team[0] = TeamShare(makeAddr("a"), 5_000);
                o.team[1] = TeamShare(makeAddr("b"), 5_000);
                _revertsLaunch(o);
            }
        }
    }

    function test_launchTerms_storedAndEmitted() public {
        LeafFactory.LaunchOptions memory o = _optionsFor(LaunchType.Treasury);
        address token = _launchOpts(creator, TAX, 0, o);
        assertEq(vault.beneficiaryOf(token), treasuryWallet);
        o = _optionsFor(LaunchType.Person);
        token = _launchOpts(creator, TAX, 0, o);
        assertEq(vault.refOf(token), keccak256("x:leaf"));
        assertEq(vault.beneficiaryOf(token), address(0));
        o = _optionsFor(LaunchType.Fork);
        token = _launchOpts(creator, TAX, 0, o);
        assertEq(vault.beneficiaryOf(token), forkParent);
        o = _optionsFor(LaunchType.Holders);
        token = _launchOpts(creator, TAX, 0, o);
        assertEq(vault.beneficiaryOf(token), address(0));
        assertEq(vault.refOf(token), bytes32(0));
    }

    function test_treasury_systemWalletRefused() public {
        LeafFactory.LaunchOptions memory o = _optionsFor(LaunchType.Treasury);
        address[4] memory sys = [address(vault), address(hook), address(locker), address(factory)];
        for (uint256 i; i < sys.length; ++i) {
            o.beneficiary = sys[i];
            LeafFactory.LaunchParams memory p = _params(TAX, 4 ether, 0);
            p.options = o;
            vm.prank(creator);
            vm.expectRevert(LeafFactory.InvalidCreator.selector);
            factory.launch(p);
        }
    }

    function test_cause_onlyListedWallets_andDelistingSparesLiveCoins() public {
        LeafFactory.LaunchOptions memory o = _optionsFor(LaunchType.Cause);
        o.beneficiary = makeAddr("notACause");
        _revertsLaunch(o);
        vm.prank(attacker);
        vm.expectRevert(LeafFactory.NotAdmin.selector);
        factory.setCause(attacker, true);

        address token = _launchOpts(creator, TAX, 0, _optionsFor(LaunchType.Cause));
        vm.prank(admin);
        factory.setCause(causeWallet, false);
        _syncConfig();
        _trade(token);
        uint256 owed = vault.coinOwed(token);
        vault.payBeneficiary(token);
        assertEq(causeWallet.balance, owed, "a live coin keeps its cause");
        _revertsLaunch(_causeOptionsUnchecked());
    }

    function _causeOptionsUnchecked() internal view returns (LeafFactory.LaunchOptions memory o) {
        o.launchType = LaunchType.Cause;
        o.beneficiary = causeWallet;
    }

    function test_fork_parentMustBeACoinOnTheSameQuote() public {
        LeafFactory.LaunchOptions memory o = _optionsFor(LaunchType.Fork);
        o.beneficiary = makeAddr("notACoin");
        _revertsLaunch(o);
        MockERC20 q = _listedQuote("QT", 6, 1, 1_000);
        o.beneficiary = _launchQuote(creator, address(q), TAX, 4e6, 0);
        _revertsLaunch(o);
    }

    // ---------------------------------------------------------------------
    // Direct types
    // ---------------------------------------------------------------------

    /// @notice Only Creator, Team, Repo and Fork pay a claim, each to its own wallet.
    function test_claimCreator_whoCanClaim() public {
        LaunchType[15] memory all = _allTypes();
        for (uint256 i; i < all.length; ++i) {
            LaunchType t = all[i];
            address token = _launchType(t, TAX);
            _trade(token);
            bool pays = t == LaunchType.Creator || _isSplit(t);
            if (pays) {
                uint256 want = t == LaunchType.Creator ? vault.coinOwed(token) : vault.creatorOwed(token);
                assertEq(vault.claimable(token, creator), want);
                uint256 b = creator.balance;
                vm.prank(creator);
                assertEq(vault.claimCreator(token), want);
                assertEq(creator.balance - b, want);
                assertEq(vault.directPaid(token), want);
            } else if (t == LaunchType.Team) {
                vm.prank(makeAddr("teamA"));
                assertEq(vault.claimCreator(token), 21.25e15 * 6 / 10);
                vm.prank(creator);
                vm.expectRevert(LeafFeeVault.NotCreator.selector);
                vault.claimCreator(token);
            } else {
                vm.prank(creator);
                vm.expectRevert(LeafFeeVault.NotCreator.selector);
                vault.claimCreator(token);
                vm.prank(distributor);
                vm.expectRevert(LeafFeeVault.NotCreator.selector);
                vault.claimCreatorAmount(token, 1, distributor);
            }
            _assertBooks();
        }
    }

    function test_payBeneficiary_treasuryAndCause_anyoneCalls_fixedWallet() public {
        LaunchType[2] memory types = [LaunchType.Treasury, LaunchType.Cause];
        for (uint256 i; i < 2; ++i) {
            address token = _launchType(types[i], TAX);
            address wallet = vault.beneficiaryOf(token);
            _trade(token);
            uint256 owed = vault.coinOwed(token);
            assertEq(owed, 21.25e15);
            assertEq(vault.claimable(token, wallet), owed);
            uint256 b = wallet.balance;
            vm.expectEmit(true, true, true, true, address(vault));
            emit Paid(token, LeafFeeVault.Role(uint8(types[i])), wallet, owed);
            vm.prank(attacker);
            assertEq(vault.payBeneficiary(token), owed);
            assertEq(wallet.balance - b, owed, "paid to the fixed wallet");
            assertEq(attacker.balance, ACTOR_BALANCE, "the caller gets nothing");
            assertEq(vault.coinOwed(token), 0);
            assertEq(vault.directPaid(token), owed);
            vm.expectRevert(LeafFeeVault.NothingToClaim.selector);
            vault.payBeneficiary(token);
            // The distributor has no path to it.
            _trade(token);
            (address[] memory to, uint256[] memory amt) = _payList(distributor, 1);
            vm.prank(distributor);
            vm.expectRevert(LeafFeeVault.WrongLaunchType.selector);
            vault.withdrawPot(token, to, amt, 0);
            _assertBooks();
        }
    }

    function test_revert_payBeneficiary_otherTypes() public {
        LaunchType[15] memory all = _allTypes();
        for (uint256 i; i < all.length; ++i) {
            if (all[i] == LaunchType.Treasury || all[i] == LaunchType.Cause) continue;
            address token = _launchType(all[i], TAX);
            _trade(token);
            vm.expectRevert(LeafFeeVault.WrongLaunchType.selector);
            vault.payBeneficiary(token);
        }
    }

    // ---------------------------------------------------------------------
    // Burn
    // ---------------------------------------------------------------------

    /// @notice A Burn coin burns the coin's part of every trade inside the trade, in all four swap modes, and the
    ///         trader gets exactly what a Creator coin's trader would.
    function test_burn_everySwapMode_burnsTheCoinsPart() public {
        address token = _launchType(LaunchType.Burn, TAX);
        address twin = _launchType(LaunchType.Creator, TAX);
        _skipSniperWindow(token);
        address t = traders[0];
        uint256 s0 = IERC20(token).totalSupply();

        vm.expectEmit(true, false, false, false, address(hook));
        emit AutoBurned(token, 21.25e15, 0);
        uint256 got = _buy(t, token, 1 ether);
        uint256 gotTwin = _buy(t, twin, 1 ether);
        assertEq(got, gotTwin, "an exact-in buy is priced before the burn");
        uint256 s1 = IERC20(token).totalSupply();
        assertLt(s1, s0, "exact-in buy burned");

        _sell(t, token, got / 2);
        uint256 s2 = IERC20(token).totalSupply();
        assertLt(s2, s1, "exact-in sell burned");

        _buyExactOut(t, token, 1e24, 1 ether);
        uint256 s3 = IERC20(token).totalSupply();
        assertLt(s3, s2, "exact-out buy burned");

        _sellExactOut(t, token, 0.01 ether);
        assertLt(IERC20(token).totalSupply(), s3, "exact-out sell burned");

        assertEq(vault.coinOwed(token), 0);
        assertEq(IERC20(token).balanceOf(address(hook)), 0, "the hook keeps no tokens");
        assertEq(IERC20(token).balanceOf(address(vault)), 0);
        _assertBooks();
        vault.sweep(_one(token));
        vault.sweepHot(_one(token));
        assertEq(vault.totalOwed(NATIVE) - vault.tokenOwed(twin), 0);
    }

    /// @notice The launch's own first buy on a Burn coin burns too, and the launcher gets its full first buy.
    function test_burn_firstBuyAtLaunch() public {
        LeafFactory.LaunchParams memory p = _params(TAX, 4 ether, 0);
        p.options = _optionsFor(LaunchType.Burn);
        vm.prank(creator);
        address token = factory.launch{value: 0.1 ether}(p);
        assertGt(IERC20(token).balanceOf(creator), 0);
        assertLt(IERC20(token).totalSupply() + IERC20(token).balanceOf(address(0)), 1_000_000_000e18);
        _assertBooks();
    }

    /// @notice Burn with an ERC-20 quote.
    function test_burn_erc20Quote() public {
        MockERC20 q = _listedQuote("QT", 6, 1, 1_000);
        LeafFactory.LaunchParams memory p = _paramsQ(address(q), TAX, 4e6, 0, 0);
        p.options.launchType = LaunchType.Burn;
        q.mint(creator, 1e6);
        vm.startPrank(creator);
        q.approve(address(factory), type(uint256).max);
        address token = factory.launch(p);
        vm.stopPrank();
        _skipSniperWindow(token);
        uint256 s0 = IERC20(token).totalSupply();
        _fundQuote(token, traders[0], 10e6);
        _buy(traders[0], token, 1e6);
        assertLt(IERC20(token).totalSupply(), s0);
        Currency c = Currency.wrap(address(q));
        assertEq(_vaultClaims(c), vault.totalOwed(c));
        assertEq(vault.platformOwed(token), 12_750, "30% of 4.25% of 1 unit");
        assertEq(vault.hotOwed(token), 8_500, "20% of 4.25% of 1 unit");
    }

    // ---------------------------------------------------------------------
    // Payout pots: Holders, Top10, Repo, Bagwork, Jackpot (Person moves only to its account: Escrow.t.sol)
    // ---------------------------------------------------------------------

    function test_withdrawPot_recipientCapsByType() public {
        LaunchType[5] memory types =
            [LaunchType.Holders, LaunchType.Top10, LaunchType.Repo, LaunchType.Bagwork, LaunchType.Jackpot];
        uint256[5] memory caps = [uint256(50), 10, 50, 50, 1];
        for (uint256 i; i < types.length; ++i) {
            address token = _launchType(types[i], TAX);
            _trade(token);
            uint256 pot = vault.coinOwed(token);
            string memory tag = vm.toString(i);
            (address[] memory to, uint256[] memory amt) = _payMany(tag, caps[i] + 1, 1);
            if (caps[i] < 50) {
                vm.prank(distributor);
                vm.expectRevert(LeafFeeVault.TooManyRecipients.selector);
                vault.withdrawPot(token, to, amt, 0);
            }
            (to, amt) = _payMany(tag, caps[i], pot / caps[i]);
            vm.expectEmit(true, true, true, true, address(vault));
            emit Paid(token, LeafFeeVault.Role(uint8(types[i])), to[0], pot / caps[i]);
            vm.prank(distributor);
            vault.withdrawPot(token, to, amt, 0);
            assertEq(to[0].balance, pot / caps[i]);
            assertEq(vault.potNonce(token), 1);
            (LaunchType potTag, uint256 owed, uint256 paid, uint256 nonce) = vault.potOf(token);
            assertEq(uint8(potTag), uint8(types[i]), "the pot is tagged by type");
            assertEq(owed + paid, pot);
            assertEq(nonce, 1);
            _assertBooks();
        }
    }

    function test_holdersPot_paidOnlyByTheDistributor() public {
        address token = _launchType(LaunchType.Holders, TAX);
        _trade(token);
        assertEq(vault.coinOwed(token), 21.25e15);
        (address[] memory to, uint256[] memory amounts) = _payMany("h", 3, 0);
        amounts[0] = 15e15;
        amounts[1] = 5e15;
        amounts[2] = 1.25e15;
        address[3] memory others = [attacker, creator, admin];
        for (uint256 i; i < 3; ++i) {
            vm.prank(others[i]);
            vm.expectRevert(LeafFeeVault.NotDistributor.selector);
            vault.withdrawPot(token, to, amounts, 0);
        }
        amounts[2] = 1.25e15 + 1;
        vm.prank(distributor);
        vm.expectRevert(LeafFeeVault.AmountTooHigh.selector);
        vault.withdrawPot(token, to, amounts, 0);
        amounts[2] = 1.25e15;
        vm.prank(distributor);
        assertEq(vault.withdrawPot(token, to, amounts, 0), 21.25e15);
        assertEq(to[0].balance, 15e15);
        assertEq(to[2].balance, 1.25e15);
        assertEq(vault.coinOwed(token), 0);
        assertEq(vault.potPaid(token), 21.25e15);
        _assertBooks();
    }

    function test_withdrawPot_inputChecks() public {
        address token = _launchType(LaunchType.Holders, TAX);
        _trade(token);
        address[] memory to = new address[](1);
        uint256[] memory two = new uint256[](2);
        vm.startPrank(distributor);
        vm.expectRevert(LeafFeeVault.LengthMismatch.selector);
        vault.withdrawPot(token, to, two, 0);
        uint256[] memory one = new uint256[](1);
        one[0] = 1;
        vm.expectRevert(DexBase.ZeroAddress.selector);
        vault.withdrawPot(token, to, one, 0);
        to[0] = makeAddr("h");
        one[0] = 0;
        vm.expectRevert(LeafFeeVault.NothingToClaim.selector);
        vault.withdrawPot(token, to, one, 0);
        vm.stopPrank();
    }

    /// @notice Only the payout pots can be withdrawn; every other type's money has its own path.
    function test_revert_withdrawPot_otherTypes() public {
        (address[] memory to, uint256[] memory amt) = _payList(makeAddr("h"), 1);
        LaunchType[11] memory types = [
            LaunchType.Creator,
            LaunchType.Team,
            LaunchType.Treasury,
            LaunchType.Buyback,
            LaunchType.Burn,
            LaunchType.Liquidity,
            LaunchType.Cashback,
            LaunchType.Cause,
            LaunchType.Fork,
            LaunchType.Person,
            LaunchType.Crosschain
        ];
        for (uint256 i; i < types.length; ++i) {
            address token = _launchType(types[i], TAX);
            _trade(token);
            uint256 owed = vault.coinOwed(token);
            vm.prank(distributor);
            vm.expectRevert(LeafFeeVault.WrongLaunchType.selector);
            vault.withdrawPot(token, to, amt, 0);
            assertEq(vault.coinOwed(token), owed);
        }
        vm.prank(distributor);
        vm.expectRevert(LeafFeeVault.WrongLaunchType.selector);
        vault.withdrawPot(makeAddr("notAToken"), to, amt, 0);
    }

    /// @notice A payout that landed cannot run again; one that reverted can.
    function test_withdrawPot_nonce_safeToRetry() public {
        address token = _launchType(LaunchType.Jackpot, TAX);
        _trade(token);
        address h = makeAddr("winner");
        (address[] memory to, uint256[] memory amt) = _payList(h, 1e15);
        vm.prank(distributor);
        vm.expectRevert(LeafFeeVault.StaleNonce.selector);
        vault.withdrawPot(token, to, amt, 1);
        vm.prank(distributor);
        vault.withdrawPot(token, to, amt, 0);
        assertEq(vault.potNonce(token), 1);
        vm.prank(distributor);
        vm.expectRevert(LeafFeeVault.StaleNonce.selector);
        vault.withdrawPot(token, to, amt, 0);
        assertEq(h.balance, 1e15, "resending the same payout pays nothing");
        amt[0] = vault.coinOwed(token) + 1;
        vm.prank(distributor);
        vm.expectRevert(LeafFeeVault.AmountTooHigh.selector);
        vault.withdrawPot(token, to, amt, 1);
        assertEq(vault.potNonce(token), 1, "a revert uses no nonce");
        _assertBooks();
    }

    /// @notice On Repo the distributor pays the contributors' half; the creator's half is the creator's alone.
    function test_repo_halfToCreator_halfToContributors() public {
        address token = _launchType(LaunchType.Repo, TAX);
        _trade(token);
        uint256 half = vault.creatorOwed(token);
        uint256 pot = vault.coinOwed(token);
        (address[] memory to, uint256[] memory amt) = _payList(makeAddr("contributor"), pot + 1);
        vm.prank(distributor);
        vm.expectRevert(LeafFeeVault.AmountTooHigh.selector);
        vault.withdrawPot(token, to, amt, 0);
        amt[0] = pot;
        vm.prank(distributor);
        vault.withdrawPot(token, to, amt, 0);
        assertEq(vault.creatorOwed(token), half, "the pot never touches the creator's half");
        vm.prank(creator);
        vault.claimCreator(token);
        assertEq(vault.tokenOwed(token), vault.platformOwed(token) + vault.hotOwed(token));
        _assertBooks();
    }

    // ---------------------------------------------------------------------
    // Cashback
    // ---------------------------------------------------------------------

    function test_cashback_creditThenEachTraderClaims() public {
        address token = _launchType(LaunchType.Cashback, TAX);
        _trade(token);
        uint256 pot = vault.coinOwed(token);
        assertEq(vault.claimable(token, creator), 0, "no creator fee");
        address a = traders[1];
        address b = traders[2];
        address[] memory who = new address[](2);
        who[0] = a;
        who[1] = b;
        uint256[] memory amt = new uint256[](2);
        amt[0] = pot / 3;
        amt[1] = pot / 2;

        vm.prank(attacker);
        vm.expectRevert(LeafFeeVault.NotDistributor.selector);
        vault.creditCashback(token, who, amt, 0);
        vm.expectEmit(true, true, true, true, address(vault));
        emit CashbackCredited(token, a, 0, pot / 3);
        vm.prank(distributor);
        assertEq(vault.creditCashback(token, who, amt, 0), pot / 3 + pot / 2);
        assertEq(vault.cashbackOf(token, a), pot / 3);
        assertEq(vault.claimable(token, b), pot / 2);
        assertEq(vault.coinOwed(token), pot - pot / 3 - pot / 2);
        assertEq(vault.cashbackTotal(token), pot / 3 + pot / 2);
        assertEq(
            vault.tokenOwed(token),
            pot + vault.platformOwed(token) + vault.hotOwed(token),
            "credited cashback is still owed"
        );
        _assertBooks();

        vm.prank(distributor);
        vm.expectRevert(LeafFeeVault.StaleNonce.selector);
        vault.creditCashback(token, who, amt, 0);

        uint256 ab = a.balance;
        vm.prank(a);
        assertEq(vault.claimCashback(token), pot / 3);
        assertEq(a.balance - ab, pot / 3);
        vm.prank(a);
        vm.expectRevert(LeafFeeVault.NothingToClaim.selector);
        vault.claimCashback(token);
        vm.prank(attacker);
        vm.expectRevert(LeafFeeVault.NothingToClaim.selector);
        vault.claimCashback(token);
        uint256 bb = b.balance;
        vm.prank(b);
        vault.claimCashback(token);
        assertEq(b.balance - bb, pot / 2);
        assertEq(vault.cashbackTotal(token), 0);
        _assertBooks();
    }

    function test_cashback_inputChecks() public {
        address token = _launchType(LaunchType.Cashback, TAX);
        _trade(token);
        uint256 pot = vault.coinOwed(token);
        (address[] memory to, uint256[] memory amt) = _payList(traders[1], pot + 1);
        vm.startPrank(distributor);
        vm.expectRevert(LeafFeeVault.AmountTooHigh.selector);
        vault.creditCashback(token, to, amt, 0);
        amt[0] = 0;
        vm.expectRevert(LeafFeeVault.NothingToClaim.selector);
        vault.creditCashback(token, to, amt, 0);
        to[0] = address(0);
        amt[0] = 1;
        vm.expectRevert(DexBase.ZeroAddress.selector);
        vault.creditCashback(token, to, amt, 0);
        vm.stopPrank();
        address holders = _launchType(LaunchType.Holders, TAX);
        _trade(holders);
        (to, amt) = _payList(traders[1], 1);
        vm.prank(distributor);
        vm.expectRevert(LeafFeeVault.WrongLaunchType.selector);
        vault.creditCashback(holders, to, amt, 0);
    }

    // ---------------------------------------------------------------------
    // Liquidity
    // ---------------------------------------------------------------------

    function test_liquidity_beforeGraduation_buysAndBurns() public {
        address token = _launchType(LaunchType.Liquidity, TAX);
        _trade(token);
        uint256 pot = vault.coinOwed(token);
        uint256 s0 = IERC20(token).totalSupply();
        vm.prank(distributor);
        vm.expectRevert(LeafFeeVault.NotGraduated.selector);
        vault.addLiquidity(token, pot, 0);
        vm.prank(distributor);
        uint256 burned = vault.buyback(token, pot, 1, block.timestamp, 0);
        assertGt(burned, 0);
        assertEq(IERC20(token).totalSupply(), s0 - burned);
        assertEq(vault.potNonce(token), 1);
        _assertBooks();
    }

    function test_liquidity_afterGraduation_addsLockedLiquidity() public {
        address token = _launchType(LaunchType.Liquidity, TAX);
        _skipSniperWindow(token);
        _graduate(token, traders[3]);
        uint256 pot = vault.coinOwed(token);
        assertGt(pot, 0);
        vm.prank(distributor);
        vm.expectRevert(LeafFeeVault.AlreadyGraduated.selector);
        vault.buyback(token, pot, 1, block.timestamp, 0);
        vm.prank(attacker);
        vm.expectRevert(LeafFeeVault.NotDistributor.selector);
        vault.addLiquidity(token, pot, 0);
        vm.prank(address(attacker));
        vm.expectRevert(LeafLocker.NotFeeVault.selector);
        locker.addPotLiquidity(token, pot);

        vm.prank(distributor);
        (uint128 liquidity, uint256 used) = vault.addLiquidity(token, pot, 0);
        assertGt(liquidity, 0);
        assertLe(used, pot);
        assertGe(used, pot - 2, "the position takes the pot, less rounding");
        assertEq(vault.coinOwed(token), pot - used, "what it could not take stays in the pot");
        assertEq(vault.potNonce(token), 1);
        _assertBooks();

        // Sellers now trade against it, and the pool still balances.
        uint256 bal = IERC20(token).balanceOf(traders[3]);
        _sell(traders[3], token, bal / 2);
        _assertBooks();
    }

    function test_revert_addLiquidity_otherTypes() public {
        address token = _launchType(LaunchType.Buyback, TAX);
        _trade(token);
        vm.prank(distributor);
        vm.expectRevert(LeafFeeVault.WrongLaunchType.selector);
        vault.addLiquidity(token, 1, 0);
    }

    // ---------------------------------------------------------------------
    // Fork
    // ---------------------------------------------------------------------

    function test_fork_potBuysAndBurnsTheParent() public {
        address token = _launchType(LaunchType.Fork, TAX);
        address parent = forkParent;
        _trade(token);
        uint256 pot = vault.coinOwed(token);
        uint256 half = vault.creatorOwed(token);
        uint256 s0 = IERC20(parent).totalSupply();
        uint256 own = IERC20(token).totalSupply();
        uint256 parentPlatform = vault.platformOwed(parent);
        vm.prank(distributor);
        uint256 burned = vault.buyback(token, pot, 1, block.timestamp, 0);
        assertGt(burned, 0);
        assertEq(IERC20(parent).totalSupply(), s0 - burned, "the parent's supply fell");
        assertEq(IERC20(token).totalSupply(), own, "the fork's own supply did not");
        assertEq(vault.coinOwed(token), 0);
        assertEq(vault.creatorOwed(token), half, "the creator's half is untouched");
        assertGt(vault.platformOwed(parent), parentPlatform, "the buy paid the parent's tax");
        _assertBooks();
    }

    // ---------------------------------------------------------------------
    // Takeovers on split types
    // ---------------------------------------------------------------------

    function test_takeover_repoMovesOnlyTheCreatorHalf() public {
        address token = _launchType(LaunchType.Repo, TAX);
        _trade(token);
        uint256 half = vault.creatorOwed(token);
        uint256 pot = vault.coinOwed(token);
        vm.prank(creatorManager);
        vault.proposeReassign(token, creator2);
        vm.warp(block.timestamp + 24 hours);
        vm.prank(creator2);
        vault.acceptReassign(token);
        assertEq(vault.legacyOwed(token, creator), half);
        assertEq(vault.creatorOwed(token), 0);
        assertEq(vault.coinOwed(token), pot, "the pot stays");
        vm.prank(creator);
        vault.claimLegacy(token, creator);
        _assertBooks();
    }

    // ---------------------------------------------------------------------
    // Registration
    // ---------------------------------------------------------------------

    function test_revert_registerToken_onlyFactoryOnce() public {
        address token = _launchOpts(creator, TAX, 0, _typed(LaunchType.Holders));
        TeamShare[] memory none = new TeamShare[](0);
        vm.prank(attacker);
        vm.expectRevert(LeafFeeVault.NotAuthorized.selector);
        vault.registerToken(address(7), attacker, NATIVE, LaunchType.Buyback, none, 125, address(0), bytes32(0));
        vm.prank(address(factory));
        vm.expectRevert(LeafFeeVault.AlreadyRegistered.selector);
        vault.registerToken(token, attacker, NATIVE, LaunchType.Creator, none, 125, address(0), bytes32(0));
        assertEq(uint8(vault.launchTypeOf(token)), uint8(LaunchType.Holders), "the type is locked");
    }

    /// @notice A rotated distributor takes the right with it.
    function test_setDistributor_adminOnly() public {
        vm.prank(attacker);
        vm.expectRevert(LeafFeeVault.NotAuthorized.selector);
        vault.setDistributor(attacker);
        vm.prank(admin);
        vault.setDistributor(creator2);
        address token = _launchType(LaunchType.Holders, TAX);
        _trade(token);
        (address[] memory to, uint256[] memory amt) = _payList(makeAddr("h"), 1);
        vm.prank(distributor);
        vm.expectRevert(LeafFeeVault.NotDistributor.selector);
        vault.withdrawPot(token, to, amt, 0);
        vm.prank(creator2);
        vault.withdrawPot(token, to, amt, 0);
    }

    function test_sweep_leavesTheCoinsPart() public {
        address token = _launchType(LaunchType.Holders, TAX);
        _trade(token);
        uint256 pot = vault.coinOwed(token);
        assertEq(vault.sweep(_one(token)), 12.75e15);
        assertEq(vault.coinOwed(token), pot, "sweeping pays the platform only");
        assertEq(platform.balance - ACTOR_BALANCE, 12.75e15, "30% of 4.25%");
        assertEq(vault.hotOwed(token), 8.5e15, "the hot wallet's share waits for its own sweep");
        uint256 hotBefore = hot.balance;
        assertEq(vault.sweepHot(_one(token)), 8.5e15);
        assertEq(hot.balance - hotBefore, 8.5e15, "20% of 4.25%");
        assertEq(vault.coinOwed(token), pot, "sweeping the hot share leaves the pot too");
        _assertBooks();
    }
}
