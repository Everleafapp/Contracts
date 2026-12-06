// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {LeafMirror} from "../../src/LeafMirror.sol";

/// @dev Plays the NTT manager: mints to and burns from random holders, users move LEAF between themselves.
contract MirrorHandler is Test {
    LeafMirror public leaf;
    address[4] users = [address(0xA1), address(0xA2), address(0xA3), address(0xA4)];
    uint256 public minted;
    uint256 public burned;

    constructor() {
        leaf = new LeafMirror(address(this));
    }

    function mint(uint256 who, uint256 amount) external {
        uint256 room = leaf.MAX_SUPPLY() - leaf.totalSupply();
        amount = bound(amount, 0, room + room / 2 + 1);
        if (amount > room) {
            vm.expectRevert();
            leaf.mint(users[who % 4], amount);
            return;
        }
        leaf.mint(users[who % 4], amount);
        minted += amount;
    }

    /// @dev Like an outbound transfer: the user hands LEAF to the manager, the manager burns it.
    function sendOut(uint256 who, uint256 amount) external {
        address u = users[who % 4];
        amount = bound(amount, 0, leaf.balanceOf(u));
        vm.prank(u);
        leaf.transfer(address(this), amount);
        leaf.burn(amount);
        burned += amount;
    }

    function move(uint256 a, uint256 b, uint256 amount) external {
        address from = users[a % 4];
        amount = bound(amount, 0, leaf.balanceOf(from));
        vm.prank(from);
        leaf.transfer(users[b % 4], amount);
    }

    function sumBalances() external view returns (uint256 s) {
        for (uint256 i; i < 4; i++) s += leaf.balanceOf(users[i]);
        s += leaf.balanceOf(address(this));
    }
}

contract LeafMirrorInvariantTest is Test {
    MirrorHandler h;

    function setUp() public {
        h = new MirrorHandler();
        targetContract(address(h));
    }

    function invariant_capNeverExceeded() public view {
        assertLe(h.leaf().totalSupply(), h.leaf().MAX_SUPPLY());
    }

    function invariant_supplyIsMintedMinusBurned() public view {
        assertEq(h.leaf().totalSupply(), h.minted() - h.burned());
        assertEq(h.leaf().totalSupply(), h.sumBalances());
    }

    function invariant_minterFixed() public view {
        assertEq(h.leaf().minter(), address(h));
    }
}
