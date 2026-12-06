// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {LeafChallengeRegistry} from "../../src/funded/LeafChallengeRegistry.sol";
import {LeafStakePool} from "../../src/funded/LeafStakePool.sol";
import {LeafFundedAccountFactory} from "../../src/funded/LeafFundedAccountFactory.sol";
import {LeafFundedAccount} from "../../src/funded/LeafFundedAccount.sol";
import {MockToken, MockPriceSource, MockAdapter} from "./Mocks.sol";

/// @notice The whole Funded Agents stack with mock tokens, a settable price source and a mock venue.
abstract contract FundedBase is Test {
    MockToken base; // the base coin (WBNB / WETH / USDC in production)
    MockToken stakeTok; // LEAF stand-in
    MockToken tokA;
    MockToken tokB;
    MockToken tokC;
    MockToken tokD;
    MockPriceSource ps;
    MockAdapter venue;
    LeafChallengeRegistry reg;
    LeafStakePool pool;
    LeafFundedAccountFactory factory;

    address admin = makeAddr("admin");
    address treasury = makeAddr("treasury");
    uint256 attesterKey = 0xA77E57;
    address attester;
    address keeper = makeAddr("keeper");
    address ownerW = makeAddr("ownerWallet");
    address agent = makeAddr("agent");
    bytes32 constant OWNER_ID = keccak256("person-1");

    uint32 constant TIER = 1;
    uint256 constant SIZE = 5_000e18;

    function setUp() public virtual {
        vm.warp(1_800_000_000);
        attester = vm.addr(attesterKey);
        base = new MockToken("BASE");
        stakeTok = new MockToken("LEAF");
        tokA = new MockToken("A");
        tokB = new MockToken("B");
        tokC = new MockToken("C");
        tokD = new MockToken("D");
        ps = new MockPriceSource();
        ps.set(address(stakeTok), 0.01e18); // 1 LEAF = 0.01 base
        ps.set(address(tokA), 1e18);
        ps.set(address(tokB), 2e18);
        ps.set(address(tokC), 0.5e18);
        ps.set(address(tokD), 3e18);
        venue = new MockAdapter(ps, address(base));
        base.mint(address(venue), 1e30);
        tokA.mint(address(venue), 1e30);
        tokB.mint(address(venue), 1e30);
        tokC.mint(address(venue), 1e30);
        tokD.mint(address(venue), 1e30);

        reg = new LeafChallengeRegistry(admin, attester, treasury, address(base));
        pool = new LeafStakePool(admin, treasury);
        factory = new LeafFundedAccountFactory(admin, address(base), address(reg), address(pool), address(ps), treasury, attester);

        vm.startPrank(admin);
        reg.setFactory(address(factory));
        reg.setTier(
            TIER,
            LeafChallengeRegistry.Tier({
                targetBps: 800,
                maxDrawdownBps: 500,
                dailyLossBps: 300,
                minTrades: 20,
                minDays: 7,
                accountSize: uint128(SIZE),
                fee: 10e18,
                active: true
            })
        );
        pool.setStakeToken(address(stakeTok), false);
        pool.setPriceSource(address(ps));
        pool.setRegistry(address(factory));
        factory.setCaps(5_000e18, 50_000e18);
        factory.setAdapter(address(venue), true);
        factory.setKeeper(keeper, true);
        factory.setTokenRules(7 days, 100_000e18);
        vm.stopPrank();

        uint64 old = uint64(block.timestamp - 30 days);
        vm.startPrank(attester);
        factory.setToken(address(tokA), true, old, 1_000_000e18);
        factory.setToken(address(tokB), true, old, 1_000_000e18);
        factory.setToken(address(tokC), true, old, 1_000_000e18);
        factory.setToken(address(tokD), true, old, 1_000_000e18);
        vm.stopPrank();

        base.mint(treasury, 1_000_000e18);
        vm.prank(treasury);
        base.approve(address(factory), type(uint256).max);
        base.mint(ownerW, 1_000e18);
        stakeTok.mint(ownerW, 10_000_000e18);
    }

    // ---------------------------------------------------------------- signing

    function _sign(bytes32 digest) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(attesterKey, digest);
        return abi.encodePacked(r, s, v);
    }

    function _enter(address wallet, bytes32 ownerId, address agent_) internal returns (uint256 id) {
        uint256 deadline = block.timestamp + 1 hours;
        bytes memory sig = _sign(reg.entryDigest(wallet, ownerId, TIER, agent_, reg.entryNonce(wallet), deadline));
        vm.startPrank(wallet);
        base.approve(address(reg), type(uint256).max);
        id = reg.enter(TIER, ownerId, agent_, deadline, sig);
        vm.stopPrank();
    }

    function _passResult(uint256 id) internal pure returns (LeafChallengeRegistry.Result memory) {
        return LeafChallengeRegistry.Result({
            challengeId: id,
            passed: true,
            returnBps: 950,
            maxDrawdownBps: 300,
            worstDayBps: 200,
            trades: 31,
            activeDays: 8,
            tradesRoot: keccak256("trades")
        });
    }

    function _pass(uint256 id) internal {
        vm.warp(block.timestamp + 8 days);
        LeafChallengeRegistry.Result memory r = _passResult(id);
        reg.postResult(r, _sign(reg.resultDigest(r)));
    }

    function _stake(uint256 amount) internal {
        vm.startPrank(ownerW);
        stakeTok.approve(address(pool), amount);
        pool.stake(amount);
        vm.stopPrank();
    }

    /// @dev stake (1M LEAF = 10k base -> x5 = 50k capacity), challenge, pass, go live, open.
    function _openAccount() internal returns (LeafFundedAccount acct) {
        _stake(1_000_000e18);
        uint256 id = _enter(ownerW, OWNER_ID, agent);
        _pass(id);
        vm.startPrank(admin);
        factory.setFundedLive(true);
        acct = LeafFundedAccount(factory.openAccount(id, SIZE));
        vm.stopPrank();
    }

    function _buy(LeafFundedAccount a, address tok, uint256 baseIn) internal returns (uint256) {
        vm.prank(agent);
        return a.trade(address(venue), address(base), tok, baseIn, 1, "");
    }

    function _sell(LeafFundedAccount a, address tok, uint256 amt) internal returns (uint256) {
        vm.prank(agent);
        return a.trade(address(venue), tok, address(base), amt, 1, "");
    }
}
