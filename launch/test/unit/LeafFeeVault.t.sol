// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {DexBase, DexCallback, IDexManager, Currency} from "@dex/Dex.sol";
import {BaseTest} from "../utils/BaseTest.sol";
import {LeafFeeVault} from "../../src/LeafFeeVault.sol";
import {LaunchType, TeamShare} from "../../src/interfaces/ILeafLaunchpad.sol";

/// @dev Sends ETH by self-destructing, bypassing any receive.
contract ForceSender {
    constructor(address payable to) payable {
        selfdestruct(to);
    }
}

/// @dev Creator wallet that tries to claim again while being paid.
contract ReentrantCreator {
    LeafFeeVault internal immutable vault;
    address internal token;
    bool internal reenter;

    constructor(LeafFeeVault vault_) {
        vault = vault_;
    }

    function arm(address token_) external {
        token = token_;
        reenter = true;
    }

    function claim(address token_) external returns (uint256) {
        return vault.claimCreator(token_);
    }

    receive() external payable {
        if (reenter) {
            reenter = false;
            vault.claimCreator(token);
        }
    }
}

/// @dev Calls the fee vault from inside its own settlement lock.
contract LockedCaller is DexCallback {
    LeafFeeVault internal immutable vault;

    constructor(IDexManager manager_, LeafFeeVault vault_) DexBase(manager_) {
        vault = vault_;
    }

    function sweepInside(address[] calldata tokens) external {
        _lockRaw(abi.encode(tokens));
    }

    function _onLock(bytes calldata data) internal override returns (bytes memory) {
        vault.sweep(abi.decode(data, (address[])));
        return "";
    }
}

contract FeeVaultTest is BaseTest {
    event FeeCredited(address indexed token, uint256 platform, uint256 coin);
    event PlatformSet(address platform);
    event LaunchFeePaid(address indexed token, address indexed to, uint256 amount);
    event Paid(address indexed token, LeafFeeVault.Role indexed role, address indexed to, uint256 amount);
    event CreatorOffered(address indexed token, address indexed from, address indexed to);
    event CreatorAccepted(address indexed token, address indexed to);

    address internal token;

    function setUp() public override {
        super.setUp();
        token = _launch(TAX, 4 ether);
    }

    /// @dev Real fees: trading through the pool.
    function _trade(address t) internal {
        uint256 got = _buy(traders[0], t, 1 ether);
        _sell(traders[0], t, got / 2);
    }

    function _assertBooks() internal view {
        assertEq(_vaultClaims(), vault.totalOwed(NATIVE), "claims == owed");
        assertEq(address(vault).balance, 0, "no native coin held");
    }

    // ---------------------------------------------------------------------
    // Construction and wiring
    // ---------------------------------------------------------------------

    function test_wiring() public view {
        assertEq(address(vault.settlement()), settlementAddr);
        assertEq(address(vault.poolManager()), address(manager));
        assertEq(vault.platform(), platform);
        assertEq(vault.hook(), address(hook));
        assertEq(vault.factory(), address(factory));
    }

    function test_revert_zeroAddresses() public {
        address h = address(hook);
        address f = address(factory);
        vm.expectRevert(DexBase.ZeroAddress.selector);
        new LeafFeeVault(IDexManager(address(0)), platform, hot, h, f, address(escrow), creatorManager, distributor, 1 days);
        vm.expectRevert(DexBase.ZeroAddress.selector);
        new LeafFeeVault(manager, address(0), hot, h, f, address(escrow), creatorManager, distributor, 1 days);
        vm.expectRevert(DexBase.ZeroAddress.selector);
        new LeafFeeVault(manager, platform, hot, address(0), f, address(escrow), creatorManager, distributor, 1 days);
        vm.expectRevert(DexBase.ZeroAddress.selector);
        new LeafFeeVault(manager, platform, hot, h, address(0), address(escrow), creatorManager, distributor, 1 days);
        vm.expectRevert(DexBase.ZeroAddress.selector);
        new LeafFeeVault(manager, platform, hot, h, f, address(escrow), address(0), distributor, 1 days);
        vm.expectRevert(DexBase.ZeroAddress.selector);
        new LeafFeeVault(manager, platform, hot, h, f, address(escrow), creatorManager, address(0), 1 days);
        vm.expectRevert(DexBase.ZeroAddress.selector);
        new LeafFeeVault(manager, platform, address(0), h, f, address(escrow), creatorManager, distributor, 1 days);
        vm.expectRevert(DexBase.ZeroAddress.selector);
        new LeafFeeVault(manager, platform, hot, h, f, address(0), creatorManager, distributor, 1 days);
    }

    function test_revert_invalidNotice() public {
        address h = address(hook);
        address f = address(factory);
        vm.expectRevert(LeafFeeVault.InvalidNotice.selector);
        new LeafFeeVault(manager, platform, hot, h, f, address(escrow), creatorManager, distributor, 0);
        vm.expectRevert(LeafFeeVault.InvalidNotice.selector);
        new LeafFeeVault(manager, platform, hot, h, f, address(escrow), creatorManager, distributor, 7 days + 1);
        LeafFeeVault v = new LeafFeeVault(manager, platform, hot, h, f, address(escrow), creatorManager, distributor, 7 days);
        assertEq(v.reassignNotice(), 7 days);
        assertEq(v.creatorManager(), creatorManager);
    }

    // ---------------------------------------------------------------------
    // Crediting
    // ---------------------------------------------------------------------

    function test_registerCreator_onlyFactoryOnce() public {
        vm.prank(attacker);
        vm.expectRevert(LeafFeeVault.NotAuthorized.selector);
        vault.registerToken(address(1), attacker, NATIVE, LaunchType.Creator, new TeamShare[](0), 125, address(0), bytes32(0));
        vm.startPrank(address(factory));
        vm.expectRevert(DexBase.ZeroAddress.selector);
        vault.registerToken(address(1), address(0), NATIVE, LaunchType.Creator, new TeamShare[](0), 125, address(0), bytes32(0));
        vm.expectRevert(LeafFeeVault.AlreadyRegistered.selector);
        vault.registerToken(token, attacker, NATIVE, LaunchType.Creator, new TeamShare[](0), 125, address(0), bytes32(0));
        vm.stopPrank();
        assertEq(vault.creatorOf(token), creator);
    }

    function test_credit_onlyHook() public {
        vm.prank(attacker);
        vm.expectRevert(LeafFeeVault.NotAuthorized.selector);
        vault.credit(token, NATIVE, 1 ether, TAX_PIPS);
        vm.prank(address(locker));
        vm.expectRevert(LeafFeeVault.NotAuthorized.selector);
        vault.credit(token, NATIVE, 1 ether, TAX_PIPS);
    }

    function testFuzz_credit_splitsExactly(uint128 fee) public {
        vm.prank(address(hook));
        vault.credit(token, NATIVE, fee, TAX_PIPS);
        uint256 coin = _coinPart(fee, TAX_PIPS, TAX_PIPS);
        uint256 hotPart = _hotPart(fee, TAX_PIPS, TAX_PIPS);
        assertEq(vault.hotOwed(token), hotPart, "hot wallet: 20% of the tier");
        assertEq(vault.platformOwed(token), uint256(fee) - coin - hotPart, "platform: the rest of the tier");
        assertEq(vault.coinOwed(token), coin, "the creator gets the coin's part");
        assertEq(vault.totalOwed(NATIVE), fee);
    }

    /// @dev Creator type at 4.25%: 50% of the fee is the coin's, 30% the platform's, 20% the hot wallet's.
    function test_tradingFeesArriveAsClaimsSplitByTheTier() public {
        uint256 c0 = _vaultClaims();
        _trade(token);
        uint256 fees = _vaultClaims() - c0;
        assertGt(fees, 0);
        assertEq(vault.coinOwed(token) + vault.hotOwed(token) + vault.platformOwed(token), fees);
        assertApproxEqAbs(vault.coinOwed(token), fees * 50 / 100, 4);
        assertApproxEqAbs(vault.hotOwed(token), fees * 20 / 100, 4);
        assertApproxEqAbs(vault.platformOwed(token), fees * 30 / 100, 4);
        _assertBooks();
    }

    function test_creditLaunchFee_onlyFactory_paidToPlatform() public {
        vm.prank(attacker);
        vm.expectRevert(LeafFeeVault.NotAuthorized.selector);
        vault.creditLaunchFee{value: 1 ether}(token);

        vm.prank(admin);
        factory.setLaunchFee(0.01 ether);
        _syncConfig();
        uint256 c0 = _vaultClaims();
        uint256 tb = platform.balance;
        vm.expectEmit(true, true, false, true, address(vault));
        emit LaunchFeePaid(factory.predictTokenAddress(creator2, _params(TAX, 4 ether, 0)), platform, 0.01 ether);
        vm.prank(creator2);
        address t2 = factory.launch{value: 0.01 ether}(_params(TAX, 4 ether, 0));
        assertEq(vault.launchFeePaid(t2), 0.01 ether);
        assertEq(platform.balance - tb, 0.01 ether, "the platform has it at once");
        assertEq(_vaultClaims(), c0, "no claim held for it");
        _assertBooks();

        vm.prank(address(factory));
        vault.creditLaunchFee{value: 0}(t2); // zero is a no-op
        assertEq(vault.launchFeePaid(t2), 0.01 ether);
    }

    function test_revert_credit_wrongCurrency() public {
        vm.prank(address(hook));
        vm.expectRevert(LeafFeeVault.WrongCurrency.selector);
        vault.credit(token, Currency.wrap(address(0x1234)), 1 ether, TAX_PIPS);
    }

    // ---------------------------------------------------------------------
    // Creator claims
    // ---------------------------------------------------------------------

    function test_claimCreator_paysNativeToTheCreator() public {
        _trade(token);
        uint256 owed = vault.coinOwed(token);
        uint256 before = creator.balance;
        vm.expectEmit(true, true, true, true, address(vault));
        emit Paid(token, LeafFeeVault.Role.Creator, creator, owed);
        vm.prank(creator);
        assertEq(vault.claimCreator(token), owed);
        assertEq(creator.balance - before, owed, "paid in the native coin");
        assertEq(vault.coinOwed(token), 0);
        assertEq(vault.directPaid(token), owed);
        _assertBooks();

        vm.prank(creator);
        vm.expectRevert(LeafFeeVault.NothingToClaim.selector);
        vault.claimCreator(token);
    }

    function test_revert_claimCreator_notCreator() public {
        _trade(token);
        vm.prank(attacker);
        vm.expectRevert(LeafFeeVault.NotCreator.selector);
        vault.claimCreator(token);
    }

    function test_handoff_twoStep() public {
        _trade(token);
        vm.prank(attacker);
        vm.expectRevert(LeafFeeVault.NotCreator.selector);
        vault.offerCreator(token, attacker);

        vm.expectEmit(true, true, true, false, address(vault));
        emit CreatorOffered(token, creator, handoff);
        vm.prank(creator);
        vault.offerCreator(token, handoff);
        vm.prank(attacker);
        vm.expectRevert(LeafFeeVault.NotPendingCreator.selector);
        vault.acceptCreator(token);

        vm.expectEmit(true, true, false, false, address(vault));
        emit CreatorAccepted(token, handoff);
        vm.prank(handoff);
        vault.acceptCreator(token);
        assertEq(vault.creatorOf(token), handoff);
        assertEq(vault.pendingCreator(token), address(0));

        vm.prank(creator);
        vm.expectRevert(LeafFeeVault.NotCreator.selector);
        vault.claimCreator(token);
        uint256 owed = vault.coinOwed(token);
        uint256 before = handoff.balance;
        vm.prank(handoff);
        vault.claimCreator(token);
        assertEq(handoff.balance - before, owed, "unclaimed fees move with the role");
    }

    function test_handoff_cancel() public {
        vm.startPrank(creator);
        vault.offerCreator(token, handoff);
        vault.offerCreator(token, address(0));
        vm.stopPrank();
        vm.prank(handoff);
        vm.expectRevert(LeafFeeVault.NotPendingCreator.selector);
        vault.acceptCreator(token);
    }

    function test_claimCreator_reentryIsBlocked() public {
        ReentrantCreator bad = new ReentrantCreator(vault);
        vm.prank(address(bad));
        address t2 = factory.launch(_params(TAX, 4 ether, 0));
        _skipSniperWindow(t2);
        _trade(t2);
        uint256 owed = vault.coinOwed(t2);
        bad.arm(t2);
        vm.expectRevert();
        bad.claim(t2);
        assertEq(vault.coinOwed(t2), owed, "nothing moved");
        _assertBooks();
    }

    // ---------------------------------------------------------------------
    // Sweep
    // ---------------------------------------------------------------------

    function test_sweep_anyonePaysThePlatform() public {
        _trade(token);
        uint256 p = vault.platformOwed(token);
        uint256 tb = platform.balance;
        uint256 ab = attacker.balance;
        vm.expectEmit(true, true, true, true, address(vault));
        emit Paid(token, LeafFeeVault.Role.Platform, platform, p);
        vm.prank(attacker);
        assertEq(vault.sweep(_one(token)), p);
        assertEq(platform.balance - tb, p);
        assertEq(attacker.balance, ab, "the caller gets nothing");
        assertEq(vault.platformOwed(token), 0);
        assertEq(vault.platformPaid(token), p);
        assertGt(vault.coinOwed(token), 0, "the creator's share stays for the creator");
        _assertBooks();
    }

    function test_sweep_manyTokensSkipsEmptyOnesAndDuplicates() public {
        address t2 = _launch(575, 4 ether);
        address t3 = _launch(125, 4 ether); // never traded
        _trade(token);
        _trade(t2);
        address[] memory list = new address[](5);
        list[0] = token;
        list[1] = t3;
        list[2] = t2;
        list[3] = token; // already swept above in this same call
        list[4] = address(0xdead); // unknown
        uint256 expectP = vault.platformOwed(token) + vault.platformOwed(t2);
        assertEq(vault.sweep(list), expectP);
        _assertBooks();
        assertEq(vault.sweep(list), 0, "nothing left: returns zero, no revert");
    }

    function test_sweep_insideAnotherLock() public {
        _trade(token);
        LockedCaller c = new LockedCaller(manager, vault);
        uint256 p = vault.platformOwed(token);
        uint256 pb = platform.balance;
        c.sweepInside(_one(token));
        assertEq(platform.balance - pb, p);
        _assertBooks();
    }

    function test_skim_onlyTheExcess_toThePlatform() public {
        _trade(token);
        uint256 owed = vault.totalOwed(NATIVE);
        (uint256 c0, uint256 n0) = vault.skim(NATIVE);
        assertEq(c0 + n0, 0, "nothing to skim: owed balances are never touched");
        assertEq(_vaultClaims(), owed);

        new ForceSender{value: 0.5 ether}(payable(address(vault)));
        uint256 tb = platform.balance;
        vm.prank(attacker);
        (uint256 c1, uint256 n1) = vault.skim(NATIVE);
        assertEq(c1, 0);
        assertEq(n1, 0.5 ether, "forced native skimmed");
        assertEq(platform.balance - tb, 0.5 ether);
        assertEq(_vaultClaims(), owed, "owed untouched");
        assertEq(vault.coinOwed(token) + vault.hotOwed(token) + vault.platformOwed(token), owed);
    }

    /// @notice A platform that refuses native makes skim revert and changes nothing.
    function test_revert_skim_platformRefusesNative() public {
        LeafFeeVault v = new LeafFeeVault(
            manager,
            address(tokenDeployer), // no receive()
            hot,
            address(hook),
            address(factory),
            address(escrow),
            creatorManager,
            distributor,
            1 days
        );
        new ForceSender{value: 1 ether}(payable(address(v)));
        vm.expectRevert(LeafFeeVault.SkimFailed.selector);
        v.skim(NATIVE);
        assertEq(address(v).balance, 1 ether);
    }

    function test_settlementCallback_onlySettlement() public {
        bytes memory data = keccak256(bytes(DEX_NAME)) == keccak256("v4")
            ? abi.encodeWithSignature("unlockCallback(bytes)", bytes(""))
            : abi.encodeWithSignature("lockAcquired(bytes)", bytes(""));
        vm.prank(attacker);
        (bool ok, bytes memory ret) = address(vault).call(data);
        assertFalse(ok);
        assertEq(bytes4(ret), DexCallback.NotSettlement.selector);
    }

    // ---------------------------------------------------------------------
    // Wallets
    // ---------------------------------------------------------------------

    function test_setPlatform_adminOnly_nextSweepPaysTheNewWallet() public {
        _trade(token);
        address newPlatform = makeAddr("newPlatform");
        vm.prank(attacker);
        vm.expectRevert(LeafFeeVault.NotAuthorized.selector);
        vault.setPlatform(attacker);
        vm.startPrank(admin);
        vm.expectRevert(DexBase.ZeroAddress.selector);
        vault.setPlatform(address(0));
        vm.expectEmit(false, false, false, true, address(vault));
        emit PlatformSet(newPlatform);
        vault.setPlatform(newPlatform);
        vm.stopPrank();
        uint256 p = vault.platformOwed(token);
        uint256 owedCoin = vault.coinOwed(token);
        vault.sweep(_one(token));
        assertEq(newPlatform.balance, p);
        assertEq(vault.coinOwed(token), owedCoin, "the rotation cannot touch the coin's part");
        _assertBooks();
    }

    function test_balancesView() public {
        _trade(token);
        vm.prank(creator);
        vault.claimCreator(token);
        _trade(token);
        vault.sweep(_one(token));
        (uint256 cu, uint256 hu, uint256 pu, uint256 dp, uint256 potp, uint256 pp) = vault.balances(token);
        assertEq(cu, vault.coinOwed(token));
        assertEq(hu + pu, 0);
        assertEq(dp, vault.directPaid(token));
        assertEq(potp, 0, "no pot on a Creator coin");
        assertEq(pp, vault.platformPaid(token));
        assertGt(dp, 0);
        assertGt(pp, 0);

        address coin = _launchOpts(creator, TAX, 0, _optionsFor(LaunchType.Repo));
        _skipSniperWindow(coin);
        _trade(coin);
        (cu, hu,,,,) = vault.balances(coin);
        assertGt(cu, 0, "the contributors' pot");
        assertApproxEqAbs(hu, cu, 1, "the creator's half");
    }
}
