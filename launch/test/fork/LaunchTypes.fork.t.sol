// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/console2.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IDexManager} from "@dex/Dex.sol";
import {DexFork} from "@dex/DexFork.sol";
import {BaseTest} from "../utils/BaseTest.sol";
import {LaunchType} from "../../src/interfaces/ILeafLaunchpad.sol";

/// @notice All fifteen launch types on live DEX state (BNB Chain on the Infinity build, Robinhood Chain on v4): each is
///         launched, bought and sold, and its claim or distribute path run, against the chain's own pool manager. Read-only
///         fork: nothing is broadcast. Needs LEAF_FORK=true; skips cleanly without it, and if the RPC cannot be reached.
contract LaunchTypesForkTest is BaseTest {
    DexFork.Chain internal live;

    function setUp() public override {
        if (!vm.envOr("LEAF_FORK", false)) {
            vm.skip(true);
            return;
        }
        live = DexFork.chain(0);
        try vm.createSelectFork(live.rpc) returns (uint256) {}
        catch {
            console2.log("skipping: cannot reach", live.rpc);
            vm.skip(true);
            return;
        }
        assertEq(block.chainid, live.chainId, "wrong chain");
        super.setUp();
    }

    function _actorSalt() internal pure override returns (string memory) {
        return "@leaf-fork";
    }

    function _installDex() internal override {
        manager = IDexManager(live.manager);
        settlementAddr = live.settlement;
    }

    function _dexPermit2() internal view override returns (address) {
        return live.permit2;
    }

    function _pay(address to, uint256 amount) internal pure returns (address[] memory a, uint256[] memory b) {
        a = new address[](1);
        b = new uint256[](1);
        a[0] = to;
        b[0] = amount;
    }

    function test_fork_everyLaunchType() public {
        for (uint8 i; i < 15; ++i) {
            LaunchType t = LaunchType(i);
            address token = _launchOpts(creator, TAX, 0, _optionsFor(t));
            _skipSniperWindow(token);
            uint256 supply = IERC20(token).totalSupply();
            uint256 got = _buy(traders[0], token, 0.5 ether);
            _sell(traders[0], token, got / 2);
            _runPath(token, t, supply);
            assertEq(_vaultClaims(), vault.totalOwed(NATIVE), "claims == owed");
        }
    }

    function _runPath(address token, LaunchType t, uint256 supply) internal {
        uint256 pot = vault.coinOwed(token);
        if (t == LaunchType.Burn) {
            assertLt(IERC20(token).totalSupply(), supply, "burned in the trades");
            assertEq(pot, 0);
        } else if (t == LaunchType.Creator || t == LaunchType.Repo || t == LaunchType.Fork) {
            uint256 b = creator.balance;
            vm.prank(creator);
            uint256 paid = vault.claimCreator(token);
            assertGt(paid, 0);
            assertEq(creator.balance - b, paid);
        } else if (t == LaunchType.Team) {
            vm.prank(makeAddr("teamA"));
            assertGt(vault.claimCreator(token), 0);
        } else if (t == LaunchType.Treasury || t == LaunchType.Cause) {
            address w = vault.beneficiaryOf(token);
            uint256 b = w.balance;
            vault.payBeneficiary(token);
            assertEq(w.balance - b, pot);
        } else if (t == LaunchType.Cashback) {
            (address[] memory to, uint256[] memory amt) = _pay(traders[1], pot);
            vm.prank(distributor);
            vault.creditCashback(token, to, amt, 0);
            uint256 b = traders[1].balance;
            vm.prank(traders[1]);
            vault.claimCashback(token);
            assertEq(traders[1].balance - b, pot);
        }
        if (
            t == LaunchType.Holders || t == LaunchType.Top10 || t == LaunchType.Person || t == LaunchType.Repo
                || t == LaunchType.Bagwork || t == LaunchType.Jackpot
        ) {
            pot = vault.coinOwed(token);
            address r = makeAddr(string.concat("winner", vm.toString(uint8(t))));
            (address[] memory to, uint256[] memory amt) = _pay(r, pot);
            vm.prank(distributor);
            vault.withdrawPot(token, to, amt, 0);
            assertEq(r.balance, pot);
        }
        if (t == LaunchType.Buyback || t == LaunchType.Liquidity || t == LaunchType.Fork) {
            address target = t == LaunchType.Fork ? vault.beneficiaryOf(token) : token;
            uint256 s0 = IERC20(target).totalSupply();
            uint256 spend = vault.coinOwed(token);
            vm.prank(distributor);
            uint256 burned = vault.buyback(token, spend, 1, block.timestamp, 0);
            assertEq(IERC20(target).totalSupply(), s0 - burned, "bought and burned");
        }
        if (t == LaunchType.Liquidity) {
            _graduate(token, traders[2]);
            uint256 rest = vault.coinOwed(token);
            vm.prank(distributor);
            (uint128 liquidity,) = vault.addLiquidity(token, rest, 1);
            assertGt(liquidity, 0);
            _sell(traders[2], token, IERC20(token).balanceOf(traders[2]) / 2);
        }
    }
}
