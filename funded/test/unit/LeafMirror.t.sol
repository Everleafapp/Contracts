// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {INttToken} from "ntt/interfaces/INttToken.sol";
import {LeafMirror} from "../../src/LeafMirror.sol";

contract LeafMirrorTest is Test {
    LeafMirror leaf;
    address minter = makeAddr("nttManager");
    uint256 constant CAP = 1_000_000_000e18;

    function setUp() public {
        leaf = new LeafMirror(minter);
    }

    function test_metadata() public view {
        assertEq(leaf.name(), "LEAF");
        assertEq(leaf.symbol(), "LEAF");
        assertEq(leaf.decimals(), 18);
        assertEq(leaf.MAX_SUPPLY(), CAP);
        assertEq(leaf.minter(), minter);
        assertEq(leaf.totalSupply(), 0);
    }

    function test_zeroMinterRefused() public {
        vm.expectRevert(INttToken.InvalidMinterZeroAddress.selector);
        new LeafMirror(address(0));
    }

    function test_constructorEmitsNewMinter() public {
        vm.expectEmit(false, false, false, true);
        emit INttToken.NewMinter(address(0), address(7));
        new LeafMirror(address(7));
    }

    /// @notice The selectors NTT calls, checked against the interface by value.
    function test_nttSelectors() public pure {
        assertEq(INttToken.mint.selector, bytes4(keccak256("mint(address,uint256)")));
        assertEq(INttToken.burn.selector, bytes4(keccak256("burn(uint256)")));
        assertEq(INttToken.setMinter.selector, bytes4(keccak256("setMinter(address)")));
        assertEq(INttToken.CallerNotMinter.selector, bytes4(0x5fb5729e));
        assertEq(INttToken.InvalidMinterZeroAddress.selector, bytes4(0x04a208c7));
        assertEq(INttToken.InsufficientBalance.selector, bytes4(0xcf479181));
    }

    function test_mintBurn() public {
        vm.prank(minter);
        leaf.mint(minter, 10e18);
        vm.prank(minter);
        leaf.burn(4e18);
        assertEq(leaf.balanceOf(minter), 6e18);
        assertEq(leaf.totalSupply(), 6e18);
    }

    function test_burnMoreThanBalance() public {
        vm.prank(minter);
        leaf.mint(minter, 1e18);
        vm.prank(minter);
        vm.expectRevert(abi.encodeWithSelector(INttToken.InsufficientBalance.selector, 1e18, 2e18));
        leaf.burn(2e18);
    }

    function test_burnOnlyOwnBalance() public {
        vm.prank(minter);
        leaf.mint(address(this), 5e18);
        // the minter cannot burn anyone else's LEAF: burn() takes from the caller only
        vm.prank(minter);
        vm.expectRevert(abi.encodeWithSelector(INttToken.InsufficientBalance.selector, 0, 1));
        leaf.burn(1);
        assertEq(leaf.balanceOf(address(this)), 5e18);
    }

    function test_strangersCannotMintOrBurn(address who) public {
        vm.assume(who != minter);
        vm.prank(who);
        vm.expectRevert(abi.encodeWithSelector(INttToken.CallerNotMinter.selector, who));
        leaf.mint(who, 1);
        vm.prank(who);
        vm.expectRevert(abi.encodeWithSelector(INttToken.CallerNotMinter.selector, who));
        leaf.burn(0);
    }

    function test_setMinterAlwaysReverts(address who, address to) public {
        vm.prank(who);
        vm.expectRevert(LeafMirror.MinterIsFixed.selector);
        leaf.setMinter(to);
        assertEq(leaf.minter(), minter);
    }

    function test_capExact() public {
        vm.startPrank(minter);
        leaf.mint(address(1), CAP);
        vm.expectRevert(abi.encodeWithSelector(LeafMirror.CapExceeded.selector, CAP, 1));
        leaf.mint(address(1), 1);
        vm.stopPrank();
    }

    function testFuzz_capNeverExceeded(uint256 a, uint256 b) public {
        a = bound(a, 0, CAP);
        vm.startPrank(minter);
        leaf.mint(address(1), a);
        if (b > CAP - a) {
            vm.expectRevert(abi.encodeWithSelector(LeafMirror.CapExceeded.selector, a, b));
            leaf.mint(address(1), b);
        } else {
            leaf.mint(address(1), b);
            assertEq(leaf.totalSupply(), a + b);
        }
        vm.stopPrank();
        assertLe(leaf.totalSupply(), CAP);
    }

    function testFuzz_burnAfterMint(uint256 m, uint256 b) public {
        m = bound(m, 0, CAP);
        b = bound(b, 0, m);
        vm.startPrank(minter);
        leaf.mint(minter, m);
        leaf.burn(b);
        vm.stopPrank();
        assertEq(leaf.totalSupply(), m - b);
        // burned supply can be minted again, but never past the cap
        vm.prank(minter);
        leaf.mint(minter, CAP - (m - b));
        assertEq(leaf.totalSupply(), CAP);
    }

    /// @notice No owner, no admin surface: the only state-changing selectors are ERC-20 + mint/burn/setMinter.
    function test_noOwnerSurface() public {
        (bool ok,) = address(leaf).call(abi.encodeWithSignature("owner()"));
        assertFalse(ok);
        (ok,) = address(leaf).call(abi.encodeWithSignature("pause()"));
        assertFalse(ok);
        (ok,) = address(leaf).call(abi.encodeWithSignature("transferOwnership(address)", address(this)));
        assertFalse(ok);
    }
}
