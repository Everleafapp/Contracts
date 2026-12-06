// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Currency, DexBase} from "@dex/Dex.sol";
import {BaseTest} from "../utils/BaseTest.sol";
import {MockERC20} from "../utils/MockTokens.sol";
import {RejectingCreator} from "../utils/Harnesses.sol";
import {LeafFeeVault} from "../../src/LeafFeeVault.sol";
import {LeafConstants as C} from "../../src/libraries/LeafConstants.sol";
import {LaunchType} from "../../src/interfaces/ILeafLaunchpad.sol";

/// @notice The 50/30/20 split and the hot wallet: the shares are constants; the hot wallet is set at deploy, rotated only
///         by the factory admin, and paid by anyone's `sweepHot`; the sniper surplus is the platform's alone; every fee
///         is booked to the unit as platform + hot + coin.
contract HotWalletTest is BaseTest {
    uint16[5] internal tiers = [125, 225, 325, 425, 575];

    event FeeCredited(address indexed token, uint256 platform, uint256 hot, uint256 coin);
    event HotSet(address hot);

    function _traded(LaunchType t) internal returns (address token) {
        token = _launchOpts(creator, TAX, 0, _optionsFor(t));
        _skipSniperWindow(token);
        _buy(traders[0], token, 1 ether);
    }

    // ---------------------------------------------------------------------
    // The split is constant
    // ---------------------------------------------------------------------

    function test_split_constants() public pure {
        assertEq(C.COIN_TAX_BPS, 5_000, "coin 50%");
        assertEq(C.PLATFORM_TAX_BPS, 3_000, "platform 30%");
        assertEq(C.HOT_TAX_BPS, 2_000, "hot wallet 20%");
        assertEq(C.COIN_TAX_BPS + C.PLATFORM_TAX_BPS + C.HOT_TAX_BPS, C.BPS, "the whole tier");
    }

    /// @notice The event carries the three parts and they add up to the swap's fee.
    function test_feeCredited_carriesThreeParts() public {
        address token = _launchOpts(creator, TAX, 0, _typed(LaunchType.Creator));
        _skipSniperWindow(token);
        vm.expectEmit(true, true, true, true, address(vault));
        emit FeeCredited(token, 12.75e15, 8.5e15, 21.25e15);
        _buy(traders[0], token, 1 ether);
    }

    /// @notice Any fee, any rate the hook can charge, any tier and type: platform + hot + coin == fee to the unit, the
    ///         hot wallet gets the floor of 20% of the tier, the coin the floor of 50%, the platform the rest.
    function testFuzz_feeConservation(uint128 fee, uint8 tierSeed, uint8 typeSeed, uint24 rateSeed) public {
        uint16 taxBps = tiers[tierSeed % 5];
        LaunchType t = LaunchType(typeSeed % 16);
        uint24 rate = uint24(bound(rateSeed, uint256(taxBps) * 100, 900_000));
        address token = _launchOpts(creator, taxBps, 0, _optionsFor(t));
        uint256 owed0 = vault.totalOwed(NATIVE);

        vm.prank(address(hook));
        uint256 burnQuote = vault.credit(token, NATIVE, fee, rate);

        assertEq(vault.totalOwed(NATIVE) - owed0, uint256(fee) - burnQuote, "the vault books all it keeps");
        if (t == LaunchType.Burn) assertEq(vault.coinOwed(token), 0, "Burn keeps nothing");
        else assertEq(burnQuote, 0);
        _checkParts(token, fee, taxBps, rate, burnQuote);
    }

    function _checkParts(address token, uint256 fee, uint16 taxBps, uint24 rate, uint256 burnQuote) internal view {
        uint256 coin = vault.coinOwed(token) + vault.creatorOwed(token) + burnQuote;
        uint256 h = vault.hotOwed(token);
        uint256 p = vault.platformOwed(token);
        assertEq(p + h + coin, fee, "platform + hot + coin == fee");
        assertEq(coin, fee * (uint256(taxBps) * 50) / rate, "coin: floor of 50% of the tier");
        assertEq(h, fee * (uint256(taxBps) * 20) / rate, "hot: floor of 20% of the tier");
        assertGe(p, fee * (uint256(taxBps) * 30) / rate, "platform: at least 30% of the tier");
    }

    /// @notice In the sniper window everything above the tier is the platform's: the coin and the hot wallet get the
    ///         same as on a trade at the tier.
    function test_sniperExcess_allToThePlatform() public {
        for (uint256 i; i < tiers.length; ++i) {
            address sniped = _launchOpts(creator, tiers[i], 0, _typed(LaunchType.Creator));
            uint256 c0 = _vaultClaims();
            _buy(sniper, sniped, 1 ether);
            uint256 fee = _vaultClaims() - c0;
            assertEq(fee, 0.9 ether, "90% in the launch's second");
            uint256 coin = uint256(tiers[i]) * 5e13;
            uint256 h = uint256(tiers[i]) * 2e13;
            assertEq(vault.coinOwed(sniped), coin, "coin: 50% of the tier");
            assertEq(vault.hotOwed(sniped), h, "hot: 20% of the tier");
            assertEq(vault.platformOwed(sniped), fee - coin - h, "platform: 30% of the tier and all the surplus");
        }
    }

    /// @notice Repo and Fork halve the coin's 50%; the hot wallet and the platform are unchanged.
    function test_repoAndFork_halveTheCoinsPartOnly() public {
        LaunchType[2] memory types = [LaunchType.Repo, LaunchType.Fork];
        for (uint256 k; k < 2; ++k) {
            address token = _traded(types[k]);
            assertEq(vault.creatorOwed(token), 21.25e15 / 2, "creator: half of 50%");
            assertEq(vault.coinOwed(token), 21.25e15 - 21.25e15 / 2, "pot: the other half");
            assertEq(vault.hotOwed(token), 8.5e15);
            assertEq(vault.platformOwed(token), 12.75e15);
        }
    }

    /// @notice Burn: the coin's half is burned in the trade; the hot wallet's and the platform's parts are booked.
    function test_burn_hotShareStillBooked() public {
        address token = _traded(LaunchType.Burn);
        assertEq(vault.coinOwed(token), 0);
        assertEq(vault.hotOwed(token), 8.5e15);
        assertEq(vault.platformOwed(token), 12.75e15);
        assertEq(vault.tokenOwed(token), 21.25e15);
    }

    // ---------------------------------------------------------------------
    // Payout: anyone triggers it, it pays the hot wallet only
    // ---------------------------------------------------------------------

    function test_sweepHot_anyonePaysTheHotWallet() public {
        address token = _traded(LaunchType.Holders);
        uint256 h = vault.hotOwed(token);
        uint256 p = vault.platformOwed(token);
        uint256 pot = vault.coinOwed(token);
        uint256 hb = hot.balance;
        uint256 ab = attacker.balance;
        vm.expectEmit(true, true, true, true, address(vault));
        emit LeafFeeVault.Paid(token, LeafFeeVault.Role.Hot, hot, h);
        vm.prank(attacker);
        assertEq(vault.sweepHot(_one(token)), h);
        assertEq(hot.balance - hb, h, "paid to the hot wallet");
        assertEq(attacker.balance, ab, "the caller gets nothing");
        assertEq(vault.hotOwed(token), 0);
        assertEq(vault.hotPaid(token), h);
        assertEq(vault.platformOwed(token), p, "the platform's share is untouched");
        assertEq(vault.coinOwed(token), pot, "the pot is untouched");
        assertEq(vault.sweepHot(_one(token)), 0, "nothing left: zero, no revert");
        assertEq(_vaultClaims(), vault.totalOwed(NATIVE), "claims == owed");
    }

    function test_sweep_doesNotPayTheHotShare() public {
        address token = _traded(LaunchType.Creator);
        uint256 h = vault.hotOwed(token);
        uint256 hb = hot.balance;
        vault.sweep(_one(token));
        assertEq(vault.hotOwed(token), h);
        assertEq(hot.balance, hb);
    }

    function test_sweepHot_manyTokensAndQuotes() public {
        MockERC20 q = _listedQuote("QT", 6, 1, 1_000);
        address erc = _launchQuote(creator, address(q), TAX, 4e6, 0);
        _skipSniperWindow(erc);
        _fundQuote(erc, traders[0], 10e6);
        _buy(traders[0], erc, 1e6);
        address a = _traded(LaunchType.Creator);
        address b = _traded(LaunchType.Bagwork);
        address[] memory list = new address[](5);
        list[0] = a;
        list[1] = erc;
        list[2] = b;
        list[3] = a; // a duplicate pays nothing twice
        list[4] = address(0xdead); // not a token
        uint256 hb = hot.balance;
        assertEq(vault.sweepHot(list), 17e15 + 8_500);
        assertEq(hot.balance - hb, 17e15, "native from two coins");
        assertEq(q.balanceOf(hot), 8_500, "the ERC-20 coin pays in its quote");
        assertEq(_vaultClaims(Currency.wrap(address(q))), vault.totalOwed(Currency.wrap(address(q))));
        assertEq(_vaultClaims(), vault.totalOwed(NATIVE));
    }

    // ---------------------------------------------------------------------
    // Rotation
    // ---------------------------------------------------------------------

    function test_hot_setAtDeploy() public view {
        assertEq(vault.hot(), hot);
    }

    function test_setHot_adminOnly() public {
        address fresh = makeAddr("freshHot");
        address[6] memory others = [attacker, platform, hot, distributor, creatorManager, creator];
        for (uint256 i; i < others.length; ++i) {
            vm.prank(others[i]);
            vm.expectRevert(LeafFeeVault.NotAuthorized.selector);
            vault.setHot(fresh);
        }
        vm.prank(admin);
        vm.expectRevert(DexBase.ZeroAddress.selector);
        vault.setHot(address(0));
        assertEq(vault.hot(), hot);
    }

    /// @notice A rotation redirects the next payout, unpaid balance included, and moves nothing else.
    function test_setHot_rotatesTheNextPayout() public {
        address token = _traded(LaunchType.Creator);
        uint256 h = vault.hotOwed(token);
        uint256 coin = vault.coinOwed(token);
        uint256 p = vault.platformOwed(token);
        address fresh = makeAddr("freshHot");
        vm.expectEmit(true, true, true, true, address(vault));
        emit HotSet(fresh);
        vm.prank(admin);
        vault.setHot(fresh);
        assertEq(vault.hot(), fresh);
        assertEq(vault.hotOwed(token), h, "the balance did not move");
        assertEq(vault.coinOwed(token), coin);
        assertEq(vault.platformOwed(token), p);
        uint256 oldBalance = hot.balance;
        vault.sweepHot(_one(token));
        assertEq(fresh.balance, h, "the new wallet gets it");
        assertEq(hot.balance, oldBalance, "the old wallet gets nothing");
    }

    /// @notice A hot wallet that refuses the native coin freezes only its own payout: claims and the platform sweep go on.
    function test_rejectingHotWallet_blocksOnlyItsOwnPayout() public {
        address token = _traded(LaunchType.Creator);
        address rejecting = address(new RejectingCreator());
        vm.prank(admin);
        vault.setHot(rejecting);
        uint256 h = vault.hotOwed(token);
        vm.expectRevert();
        vault.sweepHot(_one(token));
        assertEq(vault.hotOwed(token), h, "a failed payout changes nothing");
        vault.sweep(_one(token));
        vm.prank(creator);
        vault.claimCreator(token);
        assertEq(vault.tokenOwed(token), h, "only the hot share waits");
        vm.prank(admin);
        vault.setHot(hot);
        vault.sweepHot(_one(token));
        assertEq(vault.tokenOwed(token), 0);
        assertEq(_vaultClaims(), 0);
    }

    /// @notice Paying every role of every type leaves the vault with exactly nothing but the spend-only pots.
    function test_everyRolePaid_vaultEmpty() public {
        address[] memory list = new address[](3);
        list[0] = _traded(LaunchType.Creator);
        list[1] = _traded(LaunchType.Burn);
        list[2] = _traded(LaunchType.Treasury);
        uint256 hb = hot.balance;
        vault.sweep(list);
        vault.sweepHot(list);
        vm.prank(creator);
        vault.claimCreator(list[0]);
        vault.payBeneficiary(list[2]);
        assertEq(_vaultClaims(), 0);
        assertEq(vault.totalOwed(NATIVE), 0);
        assertEq(hot.balance - hb, 3 * 8.5e15, "the hot wallet: 20% of the tier on each");
    }
}
