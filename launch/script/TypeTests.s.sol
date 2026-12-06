// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PoolKey, Currency} from "@dex/Dex.sol";
import {LeafFactory} from "../src/LeafFactory.sol";
import {LeafFeeVault} from "../src/LeafFeeVault.sol";
import {LeafEscrow} from "../src/LeafEscrow.sol";
import {LeafLocker} from "../src/LeafLocker.sol";
import {LeafHook} from "../src/LeafHook.sol";
import {LeafRouter} from "../src/LeafRouter.sol";
import {LeafToken} from "../src/LeafToken.sol";
import {LaunchType, TeamShare} from "../src/interfaces/ILeafLaunchpad.sol";

/// @title TypeTests
/// @notice Launches one obviously-labelled test coin of each of the sixteen launch types on a live deployment, trades
///         each from a test wallet so fees accrue, and runs each type's claim or distribute path. Run in phases, so the
///         sniper window (15 s) has passed before anyone trades and the account link has matured before its claim:
///           LEAF_PHASE=launch   admin lists the test cause; the tester launches the 16 coins (writes the coin list)
///           LEAF_PHASE=trade    the tester buys and sells each coin through the router
///           LEAF_PHASE=payout   every type's claim, payout, credit, buyback, account settle and link, the Crosschain
///                             creator claim and bridge release, the platform and hot sweeps
///           LEAF_PHASE=claim    after the link delay: the linked tester claims the test account's escrow balance
///           LEAF_PHASE=graduate the tester graduates the Liquidity coin, the ops bot adds its pot as liquidity, the
///                             tester sells out
///           LEAF_PHASE=finish   admin delists the test cause and sets the production target range
///         The admin lists the chain's Relay depository (`setBridgeCall`, depositNative, 68 bytes) in `launch`, and
///         `finish` makes sure it is listed.
///         Keys come from the environment (TESTER_PRIVATE_KEY, OPS_BOT_PRIVATE_KEY, ADMIN_PRIVATE_KEY, ATTESTER_PRIVATE_KEY, DEPLOYER_ADDRESS, and LEAF_TEST_CAUSE: a wallet that stands in as the cause); addresses from
///         deployments/<chain>.json (or LEAF_DEPLOYMENT_FILE). Amounts are tiny on purpose.
///         The Crosschain release goes into the bridge call the escrow lists (Relay's depository, `depositNative`). On a
///         live chain it needs LEAF_RELAY_REQUEST_ID, the request id of a real Relay quote for exactly that amount;
///         without it the creator claims the whole pot on this chain instead and the release is skipped.
contract TypeTests is Script {
    struct Ctx {
        LeafFactory factory;
        LeafFeeVault vault;
        LeafEscrow escrow;
        LeafLocker locker;
        LeafHook hook;
        LeafRouter router;
        uint256 testerKey;
        uint256 opsKey;
        uint256 adminKey;
        uint256 attesterKey;
        address attester;
        address tester;
        address ops;
        address admin;
        address deployer;
        address testCause;
    }

    uint256 internal constant BUY = 0.0002 ether;
    uint256 internal constant GRADUATE_BUY = 0.0013 ether;
    uint256 internal constant TEST_TARGET = 0.01 ether;
    uint256 internal constant LIQUIDITY_TARGET = 0.001 ether;
    uint256 internal constant N = 16;
    /// @dev The test account (an X account hash the server would compute) and the Crosschain destination chain.
    bytes32 internal constant TEST_ACCOUNT = keccak256("x:leaf-test");
    uint256 internal constant DEST_CHAIN = 8453; // Base; Ethereum (1) for the test coin on Base itself
    bytes4 internal constant RELAY_DEPOSIT_NATIVE = 0x49290c1c; // depositNative(address,bytes32)
    uint256 internal constant RELAY_DATA_LENGTH = 68;


    string[16] internal names = [
        "Creator",
        "Team",
        "Treasury",
        "Holders",
        "Buyback",
        "Burn",
        "Liquidity",
        "Cashback",
        "Top10",
        "Cause",
        "Person",
        "Repo",
        "Fork",
        "Bagwork",
        "Jackpot",
        "Crosschain"
    ];
    string[16] internal symbols = [
        "AECRE",
        "AETEAM",
        "AETRE",
        "AEHOLD",
        "AEBUY",
        "AEBURN",
        "AELIQ",
        "AECASH",
        "AETOP",
        "AECAUSE",
        "AEPERS",
        "AEREPO",
        "AEFORK",
        "AEBAG",
        "AEJACK",
        "AECROSS"
    ];

    function run() external {
        Ctx memory c = _ctx();
        string memory phase = vm.envString("LEAF_PHASE");
        bytes32 h = keccak256(bytes(phase));
        if (h == keccak256("launch")) _launch(c);
        else if (h == keccak256("trade")) _trade(c);
        else if (h == keccak256("payout")) _payout(c);
        else if (h == keccak256("claim")) _claim(c);
        else if (h == keccak256("graduate")) _graduate(c);
        else if (h == keccak256("finish")) _finish(c);
        else revert("LEAF_PHASE: launch | trade | payout | claim | graduate | finish");
    }

    function _ctx() internal view returns (Ctx memory c) {
        string memory json = vm.readFile(_deploymentFile());
        c.factory = LeafFactory(vm.parseJsonAddress(json, ".factory"));
        c.router = LeafRouter(payable(vm.parseJsonAddress(json, ".router")));
        c.vault = LeafFeeVault(payable(address(c.factory.feeVault())));
        c.escrow = LeafEscrow(payable(c.vault.escrow()));
        c.locker = c.factory.locker();
        c.hook = c.locker.hook();
        c.testerKey = vm.envUint("TESTER_PRIVATE_KEY");
        c.opsKey = vm.envUint("OPS_BOT_PRIVATE_KEY");
        c.adminKey = vm.envUint("ADMIN_PRIVATE_KEY");
        c.attesterKey = vm.envUint("ATTESTER_PRIVATE_KEY");
        c.attester = vm.addr(c.attesterKey);
        c.tester = vm.addr(c.testerKey);
        c.ops = vm.addr(c.opsKey);
        c.admin = vm.addr(c.adminKey);
        c.deployer = vm.envAddress("DEPLOYER_ADDRESS");
        c.testCause = vm.envAddress("LEAF_TEST_CAUSE");
        require(c.vault.distributor() == c.ops, "OPS_BOT is not the distributor");
        require(c.factory.admin() == c.admin, "ADMIN is not the factory admin");
        require(c.escrow.attester() == c.attester, "ATTESTER is not the escrow's attester");
    }

    // ---------------------------------------------------------------------
    // Phases
    // ---------------------------------------------------------------------

    function _launch(Ctx memory c) internal {
        vm.startBroadcast(c.adminKey);
        if (!c.factory.isCause(c.testCause)) {
            c.factory.setCause(c.testCause, true); // a stand-in cause for the test; delisted in `finish`
        }
        // The admin lists the chain's Relay depository for Crosschain releases (kept after the tests).
        if (c.escrow.bridgeCallLength(_bridge(), RELAY_DEPOSIT_NATIVE) != RELAY_DATA_LENGTH) {
            c.escrow.setBridgeCall(_bridge(), RELAY_DEPOSIT_NATIVE, RELAY_DATA_LENGTH);
        }
        vm.stopBroadcast();
        address[] memory coins = new address[](N);
        vm.startBroadcast(c.testerKey);
        for (uint256 i; i < N; ++i) {
            LeafFactory.LaunchParams memory p = _params(c, LaunchType(i), coins[0]);
            coins[i] = c.factory.launch(p);
            console2.log(names[i], coins[i]);
        }
        vm.stopBroadcast();
        string memory o = "coins";
        string memory json;
        for (uint256 i; i < N; ++i) {
            json = vm.serializeAddress(o, names[i], coins[i]);
        }
        vm.writeJson(json, _coinsFile());
    }

    function _trade(Ctx memory c) internal {
        address[N] memory coins = _coins();
        for (uint256 i; i < N; ++i) {
            require(block.timestamp >= c.hook.sniperWindowEnd(coins[i]), "sniper window still open");
        }
        vm.startBroadcast(c.testerKey);
        for (uint256 i; i < N; ++i) {
            _buyAndSellAll(c, coins[i], BUY);
        }
        vm.stopBroadcast();
    }

    function _payout(Ctx memory c) internal {
        address[N] memory coins = _coins();
        LeafFeeVault v = c.vault;
        address cross = coins[uint8(LaunchType.Crosschain)];
        bytes32 relayId = vm.envOr("LEAF_RELAY_REQUEST_ID", bytes32(0));
        bool release = relayId != bytes32(0) || vm.envOr("LEAF_REHEARSAL", false);
        if (relayId == bytes32(0)) relayId = keccak256("leaf-rehearsal-crosschain");

        vm.startBroadcast(c.testerKey);
        // Crosschain: the creator's way out on this chain, half of the pot (all of it when there is no bridge order)
        uint256 crossPot = v.coinOwed(cross);
        v.claimCreatorAmount(cross, release ? crossPot / 2 : crossPot, c.tester);
        // Person: anyone settles the pot into the account's escrow balance
        c.escrow.settlePerson(coins[uint8(LaunchType.Person)]);
        v.claimCreator(coins[uint8(LaunchType.Creator)]);
        v.claimCreator(coins[uint8(LaunchType.Team)]); // the tester's 50%; the other wallet keeps its own
        v.payBeneficiary(coins[uint8(LaunchType.Treasury)]);
        v.payBeneficiary(coins[uint8(LaunchType.Cause)]);
        v.claimCreator(coins[uint8(LaunchType.Repo)]); // the creator half
        v.claimCreator(coins[uint8(LaunchType.Fork)]); // the creator half
        vm.stopBroadcast();

        vm.startBroadcast(c.opsKey);
        _pay(v, coins[uint8(LaunchType.Holders)], _one(c.tester), 1);
        _pay(v, coins[uint8(LaunchType.Top10)], _two(c.tester, c.deployer), 2);
        _pay(v, coins[uint8(LaunchType.Repo)], _one(c.tester), 1);
        _bagworkToAccountAndWallets(c, coins[uint8(LaunchType.Bagwork)]);
        if (release) _releaseCrosschain(c, cross, relayId);
        _pay(v, coins[uint8(LaunchType.Jackpot)], _one(c.tester), 1);
        address cash = coins[uint8(LaunchType.Cashback)];
        uint256[] memory amt = new uint256[](1);
        amt[0] = v.coinOwed(cash);
        v.creditCashback(cash, _one(c.tester), amt, v.potNonce(cash));
        _buyback(v, coins[uint8(LaunchType.Buyback)]);
        _buyback(v, coins[uint8(LaunchType.Liquidity)]); // before graduation: bought and burned
        _buyback(v, coins[uint8(LaunchType.Fork)]); // buys the parent (the Creator coin) and burns it
        vm.stopBroadcast();

        // the attester links the test account to the tester; it can claim after the link delay
        (address linked,,) = c.escrow.linkOf(TEST_ACCOUNT);
        if (linked == address(0)) {
            vm.startBroadcast(c.attesterKey);
            c.escrow.link(TEST_ACCOUNT, c.tester);
            vm.stopBroadcast();
        }

        vm.startBroadcast(c.testerKey);
        v.claimCashback(cash);
        address[] memory all = new address[](N);
        for (uint256 i; i < N; ++i) {
            all[i] = coins[i];
        }
        v.sweep(all); // every coin's platform share, Burn's included
        v.sweepHot(all); // every coin's hot-wallet share
        vm.stopBroadcast();
    }

    /// @dev Bagwork: half of the pot to the test account in the escrow (a winner with no wallet yet), the rest to two
    ///      wallets.
    function _bagworkToAccountAndWallets(Ctx memory c, address bag) internal {
        bytes32[] memory acc = new bytes32[](1);
        acc[0] = TEST_ACCOUNT;
        uint256[] memory half = new uint256[](1);
        half[0] = c.vault.coinOwed(bag) / 2;
        c.escrow.creditAccounts(bag, acc, half, c.vault.potNonce(bag));
        _pay(c.vault, bag, _two(c.tester, c.deployer), 2);
    }

    /// @dev Crosschain: the rest of the pot into the listed bridge call (Relay's `depositNative(depositor, id)`).
    function _releaseCrosschain(Ctx memory c, address cross, bytes32 relayId) internal {
        uint256 rest = c.vault.coinOwed(cross);
        bytes memory data = abi.encodeWithSelector(RELAY_DEPOSIT_NATIVE, c.tester, relayId);
        c.escrow.releaseCrosschain(cross, rest, _bridge(), data, c.vault.potNonce(cross));
    }

    /// @dev After the link delay: the linked tester claims everything the test account holds in the native coin.
    function _claim(Ctx memory c) internal {
        (address wallet,, bool live) = c.escrow.linkOf(TEST_ACCOUNT);
        require(wallet == c.tester, "the test account is not linked to the tester");
        require(live, "the link delay has not passed yet");
        require(c.escrow.accountBalance(TEST_ACCOUNT, Currency.wrap(address(0))) > 0, "nothing waits for the test account");
        vm.startBroadcast(c.testerKey);
        c.escrow.claimAccount(TEST_ACCOUNT, Currency.wrap(address(0)), c.tester);
        vm.stopBroadcast();
        require(c.escrow.accountBalance(TEST_ACCOUNT, Currency.wrap(address(0))) == 0, "balance left");
    }

    /// @dev The chain's Relay depository: LEAF_RELAY_DEPOSITORY, the same address on every chain by default.
    function _bridge() internal view returns (address) {
        return vm.envOr("LEAF_RELAY_DEPOSITORY", address(0x4cD00E387622C35bDDB9b4c962C136462338BC31));
    }

    function _graduate(Ctx memory c) internal {
        address token = _coins()[uint8(LaunchType.Liquidity)];
        vm.startBroadcast(c.testerKey);
        _buy(c, token, GRADUATE_BUY);
        vm.stopBroadcast();
        require(c.hook.graduated(token), "not graduated");
        vm.startBroadcast(c.opsKey);
        c.vault.addLiquidity(token, c.vault.coinOwed(token), c.vault.potNonce(token));
        vm.stopBroadcast();
        vm.startBroadcast(c.testerKey);
        _sell(c, token, IERC20(token).balanceOf(c.tester));
        vm.stopBroadcast();
    }

    function _finish(Ctx memory c) internal {
        vm.startBroadcast(c.adminKey);
        if (c.escrow.bridgeCallLength(_bridge(), RELAY_DEPOSIT_NATIVE) != RELAY_DATA_LENGTH) {
            c.escrow.setBridgeCall(_bridge(), RELAY_DEPOSIT_NATIVE, RELAY_DATA_LENGTH);
        }
        if (c.factory.isCause(c.testCause)) c.factory.setCause(c.testCause, false);
        uint256 min = vm.envUint("LEAF_TARGET_MIN");
        uint256 def = vm.envUint("LEAF_TARGET_DEFAULT");
        uint256 max = vm.envUint("LEAF_TARGET_MAX");
        LeafFactory.Config memory cfg = c.factory.config();
        if (cfg.minTarget != min || cfg.defaultTarget != def || cfg.maxTarget != max) {
            c.factory.setTargetRange(min, def, max);
        }
        vm.stopBroadcast();
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    function _params(Ctx memory c, LaunchType t, address parent)
        internal
        view
        returns (LeafFactory.LaunchParams memory p)
    {
        uint256 i = uint8(t);
        p.name = string.concat("Leaf Test ", names[i]);
        p.symbol = symbols[i];
        p.description = string.concat(
            "TEST COIN, not for trading: checks the ", names[i], " launch type of the Leaf contracts."
        );
        p.taxBps = 125;
        p.target = t == LaunchType.Liquidity ? LIQUIDITY_TARGET : TEST_TARGET;
        p.configVersion = c.factory.configVersion();
        p.options.launchType = t;
        if (t == LaunchType.Team) {
            p.options.team = new TeamShare[](2);
            p.options.team[0] = TeamShare(c.tester, 5_000);
            p.options.team[1] = TeamShare(c.deployer, 5_000);
        }
        if (t == LaunchType.Treasury) p.options.beneficiary = c.admin;
        if (t == LaunchType.Cause) p.options.beneficiary = c.testCause;
        if (t == LaunchType.Fork) p.options.beneficiary = parent;
        if (t == LaunchType.Person) p.options.ref = TEST_ACCOUNT;
        if (t == LaunchType.Crosschain) {
            p.options.destChainId = block.chainid == DEST_CHAIN ? 1 : DEST_CHAIN; // never this chain
            p.options.destRecipient = abi.encodePacked(c.tester);
        }
        if (t == LaunchType.Repo) p.options.ref = keccak256("github:leaf-test/contracts");
    }

    /// @dev `LEAF_DEPLOYMENT_FILE` / `LEAF_COINS_FILE` point a rehearsal at its own records; the defaults are the live ones.
    function _deploymentFile() internal view returns (string memory) {
        return vm.envOr("LEAF_DEPLOYMENT_FILE", string.concat("deployments/", vm.toString(block.chainid), ".json"));
    }

    function _coinsFile() internal view returns (string memory) {
        return vm.envOr("LEAF_COINS_FILE", string.concat("deployments/", vm.toString(block.chainid), "-test-coins.json"));
    }

    function _coins() internal view returns (address[N] memory coins) {
        string memory json = vm.readFile(_coinsFile());
        for (uint256 i; i < N; ++i) {
            coins[i] = vm.parseJsonAddress(json, string.concat(".", names[i]));
        }
    }

    function _buyAndSellAll(Ctx memory c, address token, uint256 amount) internal {
        _buy(c, token, amount);
        _sell(c, token, IERC20(token).balanceOf(c.tester));
    }

    function _buy(Ctx memory c, address token, uint256 amount) internal {
        PoolKey memory key = c.locker.poolKey(token);
        c.router.swap{value: amount}(
            LeafRouter.Swap(key, true, true, uint128(amount), 1, c.tester, false, block.timestamp + 600)
        );
    }

    function _sell(Ctx memory c, address token, uint256 amount) internal {
        PoolKey memory key = c.locker.poolKey(token);
        IERC20(token).approve(address(c.router), amount);
        c.router.swap(LeafRouter.Swap(key, false, true, uint128(amount), 1, c.tester, false, block.timestamp + 600));
    }

    /// @dev Pays a pot out in full, split evenly over `n` wallets (the last takes the remainder).
    function _pay(LeafFeeVault v, address token, address[] memory to, uint256 n) internal {
        uint256 pot = v.coinOwed(token);
        uint256[] memory amt = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            amt[i] = i == n - 1 ? pot - pot / n * (n - 1) : pot / n;
        }
        v.withdrawPot(token, to, amt, v.potNonce(token));
    }

    function _buyback(LeafFeeVault v, address token) internal {
        v.buyback(token, v.coinOwed(token), 1, block.timestamp + 600, v.potNonce(token));
    }

    function _one(address a) internal pure returns (address[] memory r) {
        r = new address[](1);
        r[0] = a;
    }

    function _two(address a, address b) internal pure returns (address[] memory r) {
        r = new address[](2);
        r[0] = a;
        r[1] = b;
    }
}
