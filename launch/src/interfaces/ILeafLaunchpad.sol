// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Currency} from "@dex/Dex.sol";

/// @notice Where a coin's part of its tax goes, picked at launch and locked. Three families:
///           - Direct: the vault pays fixed wallets itself and nobody else can move the money. Creator, Team,
///             Treasury, Cause; and the creator half of Repo and Fork.
///           - On chain: Burn spends its part buying the coin and burning it inside the trade itself.
///           - Pots: the vault keeps a per-coin pot tagged with the type, and the distributor (ops bot) pays it out
///             by that type's rule, enforced here where it can be: Holders, Buyback, Liquidity, Cashback, Top10,
///             Person, Repo, Bagwork, Jackpot, and the parent-burn half of Fork.
/// @dev The order is the ABI: new types go at the end, and none ever moves. Same order as the site, the server and
///      the app.
enum LaunchType {
    Creator, //   0  the creator's wallet (claims)
    Team, //      1  2-10 wallets by bps (each claims its own share)
    Treasury, //  2  one wallet the creator names, e.g. a multisig (anyone can push it its balance)
    Holders, //   3  pot, paid to holders pro rata by the distributor
    Buyback, //   4  pot, spent by the distributor buying the coin and burning it
    Burn, //      5  bought and burned inside every trade; the platform keeps its usual share
    Liquidity, // 6  pot: bought and burned before graduation, added to the pool's locked liquidity after it
    Cashback, //  7  pot, credited to traders by the distributor; each trader claims their own balance
    Top10, //     8  pot, paid to at most 10 holders per payout
    Cause, //     9  one wallet from the admin's list of causes, fixed at launch (anyone can push it its balance)
    Person, //    10 pot for one account (`ref` = its account hash): moved only to that account's escrow balance
    Repo, //      11 half to the creator (claims), half a pot for a GitHub repo's contributors (`ref`)
    Fork, //      12 half to the creator (claims), half spent buying the parent coin and burning it
    Bagwork, //   13 pot, paid to the accounts that post about the coin best
    Jackpot, //   14 pot, paid to one holder per round
    Crosschain // 15 pot for an address on another chain, fixed at launch: released only through a listed bridge
    //               target, or claimed by the creator on this chain. Native-coin pairs only.
}

/// @notice One wallet of a team launch and its bps of the team's part.
struct TeamShare {
    address wallet;
    uint16 bps;
}

/// @notice LeafFeeVault surface used by the hook, locker and factory.
interface ILeafFeeVault {
    function credit(address token, Currency currency, uint256 fee, uint24 rate) external returns (uint256 burnQuote);
    function creditLaunchFee(address token) external payable;
    function registerToken(
        address token,
        address creator,
        Currency quote,
        LaunchType launchType,
        TeamShare[] calldata team,
        uint16 taxBps,
        address beneficiary,
        bytes32 ref
    ) external;
    function quoteOf(address token) external view returns (Currency);
    function creatorOf(address token) external view returns (address);
    function hook() external view returns (address);
    function factory() external view returns (address);
    function distributor() external view returns (address);
    function escrow() external view returns (address);
    function launchTypeOf(address token) external view returns (LaunchType);
    function refOf(address token) external view returns (bytes32);
    function coinOwed(address token) external view returns (uint256);
    function potNonce(address token) external view returns (uint256);
    function platform() external view returns (address);
    function withdrawPot(address token, address[] calldata to, uint256[] calldata amounts, uint256 nonce)
        external
        returns (uint256 total);
}

/// @notice What the escrow reads from the factory.
interface ILeafFactoryView {
    function admin() external view returns (address);
    function destinationOf(address token) external view returns (uint256 chainId, bytes memory recipient);
}
