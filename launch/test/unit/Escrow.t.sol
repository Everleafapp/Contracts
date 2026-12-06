// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Currency} from "@dex/Dex.sol";
import {BaseTest} from "../utils/BaseTest.sol";
import {MockERC20} from "../utils/MockTokens.sol";
import {ForceSend} from "../utils/Harnesses.sol";
import {LeafFeeVault} from "../../src/LeafFeeVault.sol";
import {LeafEscrow} from "../../src/LeafEscrow.sol";
import {LeafFactory} from "../../src/LeafFactory.sol";
import {LaunchType} from "../../src/interfaces/ILeafLaunchpad.sol";

/// @notice The per-account escrow: balances keyed by an account hash per currency across every coin; Person pots move
///         there only to their own account (anyone may settle); the attester links an account to a wallet once, live
///         after the link delay; then that wallet claims directly; re-linking is the admin's, behind a delay the
///         linked wallet can cancel; replacing a stolen attester voids its pending links.
contract EscrowTest is BaseTest {
    bytes32 internal constant ACCOUNT = keccak256("x:leaf"); // `_optionsFor(Person)` uses this hash
    bytes32 internal constant OTHER = keccak256("github:12345");

    address internal owner = makeAddr("accountOwner");
    address internal ownerNew = makeAddr("accountOwnerNewWallet");

    event AccountCredited(
        bytes32 indexed account, address indexed token, Currency indexed currency, uint256 amount, uint256 nonce
    );
    event AccountPaid(bytes32 indexed account, Currency indexed currency, address indexed to, uint256 amount);
    event AccountLinked(bytes32 indexed account, address indexed wallet, uint256 activeAt, address indexed by);

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    function _person(bytes32 account) internal returns (address token) {
        LeafFactory.LaunchOptions memory o = _typed(LaunchType.Person);
        o.ref = account;
        token = _launchOpts(creator, TAX, 0, o);
        _skipSniperWindow(token);
    }

    /// @dev A Person coin for `account` with one 1-native trade in it: its pot is 50% of 4.25%.
    function _tradedPerson(bytes32 account) internal returns (address token) {
        token = _person(account);
        _buy(traders[0], token, 1 ether);
    }

    function _link(bytes32 account, address wallet) internal {
        vm.prank(attester);
        escrow.link(account, wallet);
    }

    function _linkLive(bytes32 account, address wallet) internal {
        _link(account, wallet);
        vm.warp(block.timestamp + escrow.linkDelay());
    }

    function _bagwork() internal returns (address token) {
        token = _launchOpts(creator, TAX, 0, _typed(LaunchType.Bagwork));
        _skipSniperWindow(token);
        _buy(traders[0], token, 1 ether);
    }

    function _accounts(bytes32 a, bytes32 b) internal pure returns (bytes32[] memory arr) {
        arr = new bytes32[](2);
        arr[0] = a;
        arr[1] = b;
    }

    function _amounts(uint256 a, uint256 b) internal pure returns (uint256[] memory arr) {
        arr = new uint256[](2);
        arr[0] = a;
        arr[1] = b;
    }

    function _escrowBooks() internal view {
        assertEq(address(escrow).balance, escrow.totalHeld(NATIVE), "escrow holds exactly the native balances");
        assertEq(_vaultClaims(), vault.totalOwed(NATIVE), "vault claims == owed");
    }

    // ---------------------------------------------------------------------
    // Deploy and wiring
    // ---------------------------------------------------------------------

    function test_wiring() public view {
        assertEq(vault.escrow(), address(escrow));
        assertEq(address(escrow.vault()), address(vault));
        assertEq(address(escrow.factory()), address(factory));
        assertEq(escrow.attester(), attester);
        assertEq(escrow.linkDelay(), 24 hours);
        assertEq(escrow.RELINK_DELAY(), 7 days);
    }

    function test_constructor_checks() public {
        address v = address(vault);
        address f = address(factory);
        vm.expectRevert(LeafEscrow.ZeroAddress.selector);
        new LeafEscrow(address(0), f, attester, 1 days, address(0), bytes4(0), 0);
        vm.expectRevert(LeafEscrow.ZeroAddress.selector);
        new LeafEscrow(v, address(0), attester, 1 days, address(0), bytes4(0), 0);
        vm.expectRevert(LeafEscrow.ZeroAddress.selector);
        new LeafEscrow(v, f, address(0), 1 days, address(0), bytes4(0), 0);
        vm.expectRevert(LeafEscrow.InvalidDelay.selector);
        new LeafEscrow(v, f, attester, 0, address(0), bytes4(0), 0);
        vm.expectRevert(LeafEscrow.InvalidDelay.selector);
        new LeafEscrow(v, f, attester, 7 days + 1, address(0), bytes4(0), 0);
        vm.expectRevert(LeafEscrow.NotAContract.selector);
        new LeafEscrow(v, f, attester, 1 days, makeAddr("eoa"), bytes4(0x12345678), 100);
    }

    // ---------------------------------------------------------------------
    // Person pots go only to their account
    // ---------------------------------------------------------------------

    function test_settlePerson_anyoneMovesThePotToTheAccount() public {
        address token = _tradedPerson(ACCOUNT);
        uint256 pot = vault.coinOwed(token);
        assertEq(pot, 21.25e15, "50% of 4.25%");
        assertEq(escrow.accountBalance(ACCOUNT, NATIVE), 0);
        uint256 ab = attacker.balance;

        vm.expectEmit(true, true, true, true, address(vault));
        emit LeafFeeVault.Paid(token, LeafFeeVault.Role.Person, address(escrow), pot);
        vm.expectEmit(true, true, true, true, address(escrow));
        emit AccountCredited(ACCOUNT, token, NATIVE, pot, 0);
        vm.prank(attacker);
        assertEq(escrow.settlePerson(token), pot);

        assertEq(attacker.balance, ab, "the caller gets nothing");
        assertEq(escrow.accountBalance(ACCOUNT, NATIVE), pot, "public: what waits for the account");
        assertEq(escrow.totalHeld(NATIVE), pot);
        assertEq(vault.coinOwed(token), 0);
        assertEq(vault.potNonce(token), 1);
        _escrowBooks();

        vm.expectRevert(LeafEscrow.NothingToClaim.selector);
        escrow.settlePerson(token);
    }

    function test_settlePerson_onlyPersonCoins() public {
        address token = _bagwork();
        vm.expectRevert(LeafEscrow.WrongLaunchType.selector);
        escrow.settlePerson(token);
    }

    /// @notice Nobody, the distributor included, can send a Person pot anywhere else.
    function test_personPot_noOtherWayOut() public {
        address token = _tradedPerson(ACCOUNT);
        uint256 pot = vault.coinOwed(token);
        address[] memory to = new address[](1);
        uint256[] memory amt = new uint256[](1);
        to[0] = attacker;
        amt[0] = pot;
        address[4] memory callers = [distributor, admin, attester, attacker];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(LeafFeeVault.WrongLaunchType.selector);
            vault.withdrawPot(token, to, amt, 0);
        }
        vm.prank(creator);
        vm.expectRevert(LeafFeeVault.NotCreator.selector);
        vault.claimCreator(token);
        vm.prank(distributor);
        vm.expectRevert(LeafEscrow.WrongLaunchType.selector);
        escrow.creditAccounts(token, _accounts(OTHER, OTHER), _amounts(1, 1), 0);
        assertEq(vault.coinOwed(token), pot, "the pot did not move");
    }

    /// @notice One balance per account and currency, across all coins.
    function test_accountBalance_acrossCoinsAndCurrencies() public {
        address a = _tradedPerson(ACCOUNT);
        address b = _tradedPerson(ACCOUNT);
        address c = _tradedPerson(OTHER);
        MockERC20 q = _listedQuote("QT", 6, 1, 1_000);
        LeafFactory.LaunchParams memory p = _paramsQ(address(q), TAX, 4e6, 0, 0);
        p.options = _typed(LaunchType.Person);
        p.options.ref = ACCOUNT;
        q.mint(creator, 1e6);
        vm.startPrank(creator);
        q.approve(address(factory), type(uint256).max);
        address d = factory.launch(p);
        vm.stopPrank();
        _skipSniperWindow(d);
        _fundQuote(d, traders[0], 10e6);
        _buy(traders[0], d, 1e6);

        escrow.settlePerson(a);
        escrow.settlePerson(b);
        escrow.settlePerson(c);
        escrow.settlePerson(d);
        Currency qc = Currency.wrap(address(q));
        assertEq(escrow.accountBalance(ACCOUNT, NATIVE), 2 * 21.25e15, "two coins, one balance");
        assertEq(escrow.accountBalance(OTHER, NATIVE), 21.25e15);
        assertEq(escrow.accountBalance(ACCOUNT, qc), 21_250, "a separate balance per currency");
        assertEq(escrow.totalHeld(qc), 21_250);
        assertEq(q.balanceOf(address(escrow)), 21_250);
        _escrowBooks();
    }

    // ---------------------------------------------------------------------
    // Links and claims
    // ---------------------------------------------------------------------

    function test_link_onlyTheAttester() public {
        address[5] memory others = [attacker, admin, distributor, platform, creator];
        for (uint256 i; i < others.length; ++i) {
            vm.prank(others[i]);
            vm.expectRevert(LeafEscrow.NotAttester.selector);
            escrow.link(ACCOUNT, others[i]);
        }
        vm.startPrank(attester);
        vm.expectRevert(LeafEscrow.ZeroAccount.selector);
        escrow.link(bytes32(0), owner);
        vm.expectRevert(LeafEscrow.ZeroAddress.selector);
        escrow.link(ACCOUNT, address(0));
        vm.stopPrank();
        (address w,,) = escrow.linkOf(ACCOUNT);
        assertEq(w, address(0));
    }

    /// @notice The link is live only after the delay; then the linked wallet claims directly, to any address.
    function test_link_thenClaimAfterTheDelay() public {
        address token = _tradedPerson(ACCOUNT);
        uint256 pot = escrow.settlePerson(token);

        uint256 activeAt = block.timestamp + 24 hours;
        vm.expectEmit(true, true, true, true, address(escrow));
        emit AccountLinked(ACCOUNT, owner, activeAt, attester);
        _link(ACCOUNT, owner);
        (address w, uint256 at, bool live) = escrow.linkOf(ACCOUNT);
        assertEq(w, owner);
        assertEq(at, activeAt);
        assertFalse(live, "pending");

        vm.prank(owner);
        vm.expectRevert(LeafEscrow.NotLinkedWallet.selector);
        escrow.claimAccount(ACCOUNT, NATIVE, owner);
        vm.expectRevert(LeafEscrow.NotLinked.selector);
        escrow.payAccount(ACCOUNT, NATIVE);

        vm.warp(activeAt - 1);
        vm.prank(owner);
        vm.expectRevert(LeafEscrow.NotLinkedWallet.selector);
        escrow.claimAccount(ACCOUNT, NATIVE, owner);

        vm.warp(activeAt);
        (,, live) = escrow.linkOf(ACCOUNT);
        assertTrue(live);
        address to = makeAddr("payoutAddress");
        vm.expectEmit(true, true, true, true, address(escrow));
        emit AccountPaid(ACCOUNT, NATIVE, to, pot);
        vm.prank(owner);
        assertEq(escrow.claimAccount(ACCOUNT, NATIVE, to), pot);
        assertEq(to.balance, pot);
        assertEq(escrow.accountBalance(ACCOUNT, NATIVE), 0);
        assertEq(escrow.accountPaid(ACCOUNT, NATIVE), pot);
        assertEq(escrow.totalHeld(NATIVE), 0);
        _escrowBooks();

        vm.prank(owner);
        vm.expectRevert(LeafEscrow.NothingToClaim.selector);
        escrow.claimAccount(ACCOUNT, NATIVE, owner);
        vm.prank(owner);
        vm.expectRevert(LeafEscrow.ZeroAddress.selector);
        escrow.claimAccount(ACCOUNT, NATIVE, address(0));
    }

    /// @notice An account is linked once: the attester can neither re-link a pending nor a live account.
    function test_link_onlyOnce() public {
        _link(ACCOUNT, owner);
        vm.prank(attester);
        vm.expectRevert(LeafEscrow.AlreadyLinked.selector);
        escrow.link(ACCOUNT, attacker);
        vm.warp(block.timestamp + 24 hours);
        vm.prank(attester);
        vm.expectRevert(LeafEscrow.AlreadyLinked.selector);
        escrow.link(ACCOUNT, attacker);
        (address w,,) = escrow.linkOf(ACCOUNT);
        assertEq(w, owner);
    }

    /// @notice Strangers can never claim an account, linked or not, and the wallet of one account cannot claim another.
    function testFuzz_claimAccount_onlyTheLiveWallet(address who) public {
        vm.assume(who != owner);
        address token = _tradedPerson(ACCOUNT);
        escrow.settlePerson(token);
        address other = _tradedPerson(OTHER);
        escrow.settlePerson(other);
        vm.prank(who);
        vm.expectRevert(LeafEscrow.NotLinkedWallet.selector);
        escrow.claimAccount(ACCOUNT, NATIVE, who);
        _linkLive(ACCOUNT, owner);
        vm.prank(who);
        vm.expectRevert(LeafEscrow.NotLinkedWallet.selector);
        escrow.claimAccount(ACCOUNT, NATIVE, who);
        vm.prank(owner);
        vm.expectRevert(LeafEscrow.NotLinkedWallet.selector);
        escrow.claimAccount(OTHER, NATIVE, owner);
    }

    /// @notice After the link new fees reach the wallet without it doing anything: anyone pays the account out, and only
    ///         to its linked wallet.
    function test_payAccount_anyoneSweepsToTheLinkedWallet() public {
        address token = _tradedPerson(ACCOUNT);
        _linkLive(ACCOUNT, owner);
        escrow.settlePerson(token);
        uint256 first = escrow.accountBalance(ACCOUNT, NATIVE);
        vm.prank(attacker);
        assertEq(escrow.payAccount(ACCOUNT, NATIVE), first);
        assertEq(owner.balance, first);

        _buy(traders[1], token, 1 ether);
        escrow.settlePerson(token);
        vm.prank(distributor);
        escrow.payAccount(ACCOUNT, NATIVE);
        assertEq(owner.balance, 2 * first, "new money swept to them");
        _escrowBooks();
    }

    function test_cancelLink_adminOrAttester_whilePending() public {
        _link(ACCOUNT, attacker);
        vm.prank(attacker);
        vm.expectRevert(LeafEscrow.NotAuthorized.selector);
        escrow.cancelLink(ACCOUNT);
        vm.prank(admin);
        escrow.cancelLink(ACCOUNT);
        (address w,,) = escrow.linkOf(ACCOUNT);
        assertEq(w, address(0));
        vm.prank(admin);
        vm.expectRevert(LeafEscrow.NotPending.selector);
        escrow.cancelLink(ACCOUNT);

        // The attester links again, cancels its own mistake, and links the right wallet.
        _link(ACCOUNT, attacker);
        vm.prank(attester);
        escrow.cancelLink(ACCOUNT);
        _linkLive(ACCOUNT, owner);
        vm.prank(admin);
        vm.expectRevert(LeafEscrow.NotPending.selector);
        escrow.cancelLink(ACCOUNT);
    }

    /// @notice A stolen attester key: its links are only pending, and replacing it with `voidPending` voids every one
    ///         of them at once. Live links are not touched.
    function test_setAttester_voidsAStolenKeysPendingLinks() public {
        address token = _tradedPerson(ACCOUNT);
        escrow.settlePerson(token);
        _linkLive(OTHER, ownerNew); // an honest link, already live
        _link(ACCOUNT, attacker); // the thief's link

        address fresh = makeAddr("freshAttester");
        vm.prank(attacker);
        vm.expectRevert(LeafEscrow.NotAuthorized.selector);
        escrow.setAttester(fresh, true);
        vm.prank(admin);
        escrow.setAttester(fresh, true);
        assertEq(escrow.attester(), fresh);
        assertEq(escrow.attesterEpoch(), 1);

        (address w,, bool live) = escrow.linkOf(ACCOUNT);
        assertEq(w, address(0), "voided");
        vm.warp(block.timestamp + 30 days);
        vm.prank(attacker);
        vm.expectRevert(LeafEscrow.NotLinkedWallet.selector);
        escrow.claimAccount(ACCOUNT, NATIVE, attacker);
        (w,, live) = escrow.linkOf(OTHER);
        assertEq(w, ownerNew, "a live link survives");
        assertTrue(live);

        vm.prank(attester);
        vm.expectRevert(LeafEscrow.NotAttester.selector);
        escrow.link(ACCOUNT, attacker);
        vm.prank(fresh);
        escrow.link(ACCOUNT, owner);
        vm.warp(block.timestamp + 24 hours);
        vm.prank(owner);
        assertEq(escrow.claimAccount(ACCOUNT, NATIVE, owner), 21.25e15);
    }

    /// @notice A routine rotation (no voiding) keeps pending links.
    function test_setAttester_routineRotationKeepsPendingLinks() public {
        _link(ACCOUNT, owner);
        vm.prank(admin);
        escrow.setAttester(makeAddr("freshAttester"), false);
        assertEq(escrow.attesterEpoch(), 0);
        vm.warp(block.timestamp + 24 hours);
        (address w,, bool live) = escrow.linkOf(ACCOUNT);
        assertEq(w, owner);
        assertTrue(live);
    }

    // ---------------------------------------------------------------------
    // Re-link: the admin only, behind a delay the linked wallet can stop
    // ---------------------------------------------------------------------

    function test_relink_adminOnly_afterTheDelay() public {
        address token = _tradedPerson(ACCOUNT);
        escrow.settlePerson(token);
        _linkLive(ACCOUNT, owner);

        address[3] memory others = [attester, attacker, owner];
        for (uint256 i; i < others.length; ++i) {
            vm.prank(others[i]);
            vm.expectRevert(LeafEscrow.NotAuthorized.selector);
            escrow.proposeRelink(ACCOUNT, ownerNew);
        }
        vm.startPrank(admin);
        vm.expectRevert(LeafEscrow.InvalidRelink.selector);
        escrow.proposeRelink(ACCOUNT, owner);
        vm.expectRevert(LeafEscrow.InvalidRelink.selector);
        escrow.proposeRelink(ACCOUNT, address(0));
        vm.expectRevert(LeafEscrow.NotLinked.selector);
        escrow.proposeRelink(OTHER, ownerNew);
        escrow.proposeRelink(ACCOUNT, ownerNew);
        vm.stopPrank();
        (address to, uint64 eta) = escrow.relinkOf(ACCOUNT);
        assertEq(to, ownerNew);
        assertEq(eta, block.timestamp + 7 days);

        vm.warp(block.timestamp + 7 days - 1);
        vm.expectRevert(LeafEscrow.DelayRunning.selector);
        escrow.executeRelink(ACCOUNT);
        vm.warp(block.timestamp + 1);
        vm.prank(attacker); // anyone carries it out: the caller chooses nothing
        escrow.executeRelink(ACCOUNT);

        (address w,, bool live) = escrow.linkOf(ACCOUNT);
        assertEq(w, ownerNew);
        assertTrue(live);
        vm.prank(owner);
        vm.expectRevert(LeafEscrow.NotLinkedWallet.selector);
        escrow.claimAccount(ACCOUNT, NATIVE, owner);
        vm.prank(ownerNew);
        assertEq(escrow.claimAccount(ACCOUNT, NATIVE, ownerNew), 21.25e15);
        vm.expectRevert(LeafEscrow.NoRelink.selector);
        escrow.executeRelink(ACCOUNT);
    }

    /// @notice During the delay the linked wallet can cancel the proposal, and can claim everything first.
    function test_relink_linkedWalletCancelsAndClaims() public {
        address token = _tradedPerson(ACCOUNT);
        escrow.settlePerson(token);
        _linkLive(ACCOUNT, owner);
        vm.prank(admin);
        escrow.proposeRelink(ACCOUNT, attacker);
        vm.prank(owner);
        assertEq(escrow.claimAccount(ACCOUNT, NATIVE, owner), 21.25e15, "still the owner's during the delay");
        vm.prank(attacker);
        vm.expectRevert(LeafEscrow.NotAuthorized.selector);
        escrow.cancelRelink(ACCOUNT);
        vm.prank(owner);
        escrow.cancelRelink(ACCOUNT);
        vm.warp(block.timestamp + 7 days);
        vm.expectRevert(LeafEscrow.NoRelink.selector);
        escrow.executeRelink(ACCOUNT);
        vm.prank(owner);
        vm.expectRevert(LeafEscrow.NoRelink.selector);
        escrow.cancelRelink(ACCOUNT);
    }

    function test_relink_expiresAfterItsWindow() public {
        _linkLive(ACCOUNT, owner);
        vm.prank(admin);
        escrow.proposeRelink(ACCOUNT, ownerNew);
        vm.warp(block.timestamp + 14 days + 1);
        vm.expectRevert(LeafEscrow.RelinkExpired.selector);
        escrow.executeRelink(ACCOUNT);
    }

    /// @notice The linked wallet moves its own link at once, which also clears an admin proposal.
    function test_transferLink_byTheLinkedWalletOnly() public {
        _linkLive(ACCOUNT, owner);
        vm.prank(admin);
        escrow.proposeRelink(ACCOUNT, attacker);
        vm.prank(attacker);
        vm.expectRevert(LeafEscrow.NotLinkedWallet.selector);
        escrow.transferLink(ACCOUNT, attacker);
        vm.prank(attester);
        vm.expectRevert(LeafEscrow.NotLinkedWallet.selector);
        escrow.transferLink(ACCOUNT, attacker);
        vm.prank(owner);
        escrow.transferLink(ACCOUNT, ownerNew);
        (address w,, bool live) = escrow.linkOf(ACCOUNT);
        assertEq(w, ownerNew);
        assertTrue(live);
        (address to,) = escrow.relinkOf(ACCOUNT);
        assertEq(to, address(0), "the admin's proposal is gone");
    }

    /// @notice A pending link cannot be moved or re-linked by anyone.
    function test_pendingLink_cannotBeMoved() public {
        _link(ACCOUNT, owner);
        vm.prank(owner);
        vm.expectRevert(LeafEscrow.NotLinkedWallet.selector);
        escrow.transferLink(ACCOUNT, ownerNew);
        vm.prank(admin);
        vm.expectRevert(LeafEscrow.NotLinked.selector);
        escrow.proposeRelink(ACCOUNT, ownerNew);
    }

    // ---------------------------------------------------------------------
    // Pot payouts to accounts
    // ---------------------------------------------------------------------

    function test_creditAccounts_distributorPaysPotsToAccounts() public {
        address token = _bagwork();
        uint256 pot = vault.coinOwed(token);
        vm.prank(attacker);
        vm.expectRevert(LeafEscrow.NotDistributor.selector);
        escrow.creditAccounts(token, _accounts(ACCOUNT, OTHER), _amounts(1, 1), 0);

        vm.startPrank(distributor);
        vm.expectRevert(LeafEscrow.LengthMismatch.selector);
        escrow.creditAccounts(token, _accounts(ACCOUNT, OTHER), new uint256[](1), 0);
        vm.expectRevert(LeafEscrow.NothingToClaim.selector);
        escrow.creditAccounts(token, _accounts(ACCOUNT, OTHER), _amounts(0, 0), 0);
        vm.expectRevert(LeafFeeVault.StaleNonce.selector);
        escrow.creditAccounts(token, _accounts(ACCOUNT, OTHER), _amounts(1, 1), 1);
        vm.expectRevert(LeafFeeVault.AmountTooHigh.selector);
        escrow.creditAccounts(token, _accounts(ACCOUNT, OTHER), _amounts(pot, 1), 0);
        vm.expectRevert(LeafEscrow.ZeroAccount.selector);
        escrow.creditAccounts(token, _accounts(ACCOUNT, bytes32(0)), _amounts(1, 1), 0);
        assertEq(escrow.creditAccounts(token, _accounts(ACCOUNT, OTHER), _amounts(pot / 4, pot / 2), 0), pot / 4 + pot / 2);
        vm.stopPrank();

        assertEq(escrow.accountBalance(ACCOUNT, NATIVE), pot / 4);
        assertEq(escrow.accountBalance(OTHER, NATIVE), pot / 2);
        assertEq(vault.coinOwed(token), pot - pot / 4 - pot / 2);
        assertEq(vault.potNonce(token), 1);
        _escrowBooks();
    }

    // ---------------------------------------------------------------------
    // Skim and conservation
    // ---------------------------------------------------------------------

    function test_skim_onlyStrayMoney_toThePlatform() public {
        address token = _tradedPerson(ACCOUNT);
        uint256 pot = escrow.settlePerson(token);
        assertEq(escrow.skim(NATIVE), 0);
        new ForceSend{value: 1 ether}(payable(address(escrow)));
        uint256 pb = platform.balance;
        vm.prank(attacker);
        assertEq(escrow.skim(NATIVE), 1 ether);
        assertEq(platform.balance - pb, 1 ether);
        assertEq(escrow.accountBalance(ACCOUNT, NATIVE), pot, "balances untouched");
        _escrowBooks();
    }

    /// @notice Every unit of a Person coin's fees ends with its three recipients: platform + hot + account == fee.
    function testFuzz_personFees_conservedEndToEnd(uint96 amount, uint8 tierSeed) public {
        uint16[5] memory tiers = [uint16(125), 225, 325, 425, 575];
        uint24 rate = uint24(tiers[tierSeed % 5]) * 100;
        (address token, uint256 fee) = _personWithTrade(tiers[tierSeed % 5], bound(amount, 1e6, 50 ether));
        uint256 pb = platform.balance;
        uint256 hb = hot.balance;
        vault.sweep(_one(token));
        vault.sweepHot(_one(token));
        uint256 toAccount = _settleAndClaim(token);
        uint256 toHot = hot.balance - hb;
        assertEq((platform.balance - pb) + toHot + toAccount, fee, "platform + hot + coin == fee");
        assertEq(owner.balance, toAccount);
        assertEq(toAccount, _coinPart(fee, rate, rate), "the account: 50% of the tier");
        assertEq(toHot, _hotPart(fee, rate, rate), "the hot wallet: 20%");
        assertEq(_vaultClaims(), 0, "the vault is empty");
        assertEq(address(escrow).balance, 0, "the escrow is empty");
    }

    function _personWithTrade(uint16 tax, uint256 gross) internal returns (address token, uint256 fee) {
        LeafFactory.LaunchOptions memory o = _typed(LaunchType.Person);
        o.ref = ACCOUNT;
        token = _launchOpts(creator, tax, 0, o);
        _skipSniperWindow(token);
        vm.deal(traders[0], gross);
        uint256 c0 = _vaultClaims();
        _buy(traders[0], token, gross);
        fee = _vaultClaims() - c0;
    }

    function _settleAndClaim(address token) internal returns (uint256 toAccount) {
        if (vault.coinOwed(token) != 0) escrow.settlePerson(token);
        _linkLive(ACCOUNT, owner);
        toAccount = escrow.accountBalance(ACCOUNT, NATIVE);
        if (toAccount != 0) {
            vm.prank(owner);
            escrow.claimAccount(ACCOUNT, NATIVE, owner);
        }
    }
}
