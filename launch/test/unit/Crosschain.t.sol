// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseTest} from "../utils/BaseTest.sol";
import {MockERC20} from "../utils/MockTokens.sol";
import {LeafFeeVault} from "../../src/LeafFeeVault.sol";
import {LeafEscrow} from "../../src/LeafEscrow.sol";
import {LeafFactory} from "../../src/LeafFactory.sol";
import {LaunchType, TeamShare} from "../../src/interfaces/ILeafLaunchpad.sol";

/// @notice A stand-in for a bridge depository (Relay's takes the native coin with an order id).
contract MockBridge {
    enum Mode {
        Take,
        Revert,
        Refund
    }

    Mode public mode;
    uint256 public received;
    bytes32 public lastId;

    function setMode(Mode m) external {
        mode = m;
    }

    function depositNative(address, bytes32 id) external payable {
        if (mode == Mode.Revert) revert("bridge down");
        received += msg.value;
        lastId = id;
        if (mode == Mode.Refund) {
            (bool ok,) = msg.sender.call{value: 1}("");
            require(ok);
        }
    }

    function other(address, bytes32) external payable {}
}

/// @notice Launch type 15: the coin's 50% is a pot for an address on another chain, fixed at launch; it leaves only into
///         a bridge call the admin listed (target, selector, exact calldata length), carrying the vault's pot nonce, or
///         to the creator on this chain.
contract CrosschainTest is BaseTest {
    MockBridge internal bridge;
    bytes4 internal constant SEL = MockBridge.depositNative.selector;
    uint256 internal constant LEN = 4 + 32 + 32;
    bytes32 internal constant SOL_KEY = keccak256("a solana public key");

    event CrosschainDestinationSet(address indexed token, uint256 indexed chainId, bytes recipient);
    event CrosschainReleased(
        address indexed token,
        uint256 indexed nonce,
        uint256 amount,
        uint256 destChainId,
        bytes destRecipient,
        address indexed target,
        bytes data
    );

    function setUp() public override {
        super.setUp();
        bridge = new MockBridge();
        vm.prank(admin);
        escrow.setBridgeCall(address(bridge), SEL, LEN);
    }

    function _opts(uint256 chainId, bytes memory recipient) internal pure returns (LeafFactory.LaunchOptions memory o) {
        o.launchType = LaunchType.Crosschain;
        o.destChainId = chainId;
        o.destRecipient = recipient;
    }

    function _coin() internal returns (address token) {
        token = _launchOpts(creator, TAX, 0, _optionsFor(LaunchType.Crosschain));
        _skipSniperWindow(token);
        _buy(traders[0], token, 1 ether);
    }

    function _data(bytes32 id) internal view returns (bytes memory) {
        return abi.encodeWithSelector(SEL, address(escrow), id);
    }

    function _revertsLaunch(LeafFactory.LaunchOptions memory o, address quote) internal {
        LeafFactory.LaunchParams memory p = quote == address(0) ? _params(TAX, TARGET, 0) : _paramsQ(quote, TAX, 4e6, 0, 0);
        p.options = o;
        vm.prank(creator);
        vm.expectRevert(LeafFactory.InvalidOptions.selector);
        factory.launch(p);
    }

    // ---------------------------------------------------------------------
    // Launch
    // ---------------------------------------------------------------------

    function test_launch_destinationFixedAndReadable() public {
        LeafFactory.LaunchParams memory p = _params(TAX, TARGET, 0);
        p.options = _opts(DEST_CHAIN, abi.encodePacked(destWallet));
        address predicted = factory.predictTokenAddress(creator, p);
        vm.expectEmit(true, true, true, true, address(factory));
        emit CrosschainDestinationSet(predicted, DEST_CHAIN, abi.encodePacked(destWallet));
        vm.prank(creator);
        address token = factory.launch(p);
        (uint256 chainId, bytes memory recipient) = factory.destinationOf(token);
        assertEq(chainId, DEST_CHAIN);
        assertEq(recipient, abi.encodePacked(destWallet));
        assertEq(uint8(vault.launchTypeOf(token)), 15);
        assertEq(vault.refOf(token), keccak256(abi.encode(DEST_CHAIN, abi.encodePacked(destWallet))), "ref = its hash");
        assertEq(vault.beneficiaryOf(token), address(0));
    }

    function test_launch_solanaDestination() public {
        address token = _launchOpts(creator, TAX, 0, _opts(792703809, abi.encodePacked(SOL_KEY)));
        (uint256 chainId, bytes memory recipient) = factory.destinationOf(token);
        assertEq(chainId, 792703809);
        assertEq(recipient.length, 32);
        assertEq(bytes32(recipient), SOL_KEY);
    }

    function test_launch_otherTypesHaveNoDestination() public {
        address token = _launchOpts(creator, TAX, 0, _typed(LaunchType.Creator));
        (uint256 chainId, bytes memory recipient) = factory.destinationOf(token);
        assertEq(chainId, 0);
        assertEq(recipient.length, 0);
    }

    function test_revert_launch_badTerms() public {
        bytes memory evm = abi.encodePacked(destWallet);
        _revertsLaunch(_opts(0, evm), address(0)); // no chain
        _revertsLaunch(_opts(block.chainid, evm), address(0)); // this chain
        _revertsLaunch(_opts(DEST_CHAIN, ""), address(0)); // no recipient
        _revertsLaunch(_opts(DEST_CHAIN, new bytes(19)), address(0));
        _revertsLaunch(_opts(DEST_CHAIN, new bytes(21)), address(0));
        _revertsLaunch(_opts(DEST_CHAIN, new bytes(33)), address(0));
        _revertsLaunch(_opts(DEST_CHAIN, new bytes(20)), address(0)); // all zero
        _revertsLaunch(_opts(DEST_CHAIN, new bytes(32)), address(0)); // all zero
        LeafFactory.LaunchOptions memory o = _opts(DEST_CHAIN, evm);
        o.beneficiary = treasuryWallet;
        _revertsLaunch(o, address(0));
        o = _opts(DEST_CHAIN, evm);
        o.ref = keccak256("x");
        _revertsLaunch(o, address(0));
        o = _opts(DEST_CHAIN, evm);
        o.team = new TeamShare[](2);
        o.team[0] = TeamShare(creator, 5_000);
        o.team[1] = TeamShare(creator2, 5_000);
        _revertsLaunch(o, address(0));
    }

    /// @notice Native pairs only.
    function test_revert_launch_erc20Quote() public {
        MockERC20 q = _listedQuote("QT", 6, 1, 1_000);
        _revertsLaunch(_opts(DEST_CHAIN, abi.encodePacked(destWallet)), address(q));
    }

    /// @notice No other type may carry a destination.
    function test_revert_launch_destinationOnAnotherType() public {
        for (uint8 t; t < 15; ++t) {
            LeafFactory.LaunchOptions memory o = _optionsFor(LaunchType(t));
            o.destChainId = DEST_CHAIN;
            _revertsLaunch(o, address(0));
            o = _optionsFor(LaunchType(t));
            o.destRecipient = abi.encodePacked(destWallet);
            _revertsLaunch(o, address(0));
        }
    }

    // ---------------------------------------------------------------------
    // Accrual and the creator's way out
    // ---------------------------------------------------------------------

    function test_accrual_50PercentToThePot() public {
        address token = _coin();
        assertEq(vault.coinOwed(token), 21.25e15, "50% of 4.25%");
        assertEq(vault.hotOwed(token), 8.5e15);
        assertEq(vault.platformOwed(token), 12.75e15);
        assertEq(vault.claimable(token, creator), 21.25e15, "the creator may take it on this chain");
        assertEq(vault.claimable(token, attacker), 0);
    }

    function test_creatorClaimsOnTheSourceChain() public {
        address token = _coin();
        uint256 pot = vault.coinOwed(token);
        vm.prank(attacker);
        vm.expectRevert(LeafFeeVault.NotCreator.selector);
        vault.claimCreator(token);
        uint256 b = creator.balance;
        vm.prank(creator);
        vault.claimCreatorAmount(token, pot / 4, creator);
        vm.expectEmit(true, true, true, true, address(vault));
        emit LeafFeeVault.Paid(token, LeafFeeVault.Role.Creator, creator, pot - pot / 4);
        vm.prank(creator);
        assertEq(vault.claimCreator(token), pot - pot / 4);
        assertEq(creator.balance - b, pot);
        assertEq(vault.coinOwed(token), 0);
        vm.prank(distributor);
        vm.expectRevert(LeafFeeVault.AmountTooHigh.selector);
        escrow.releaseCrosschain(token, 1, address(bridge), _data(0), 0);
    }

    // ---------------------------------------------------------------------
    // Release
    // ---------------------------------------------------------------------

    function test_release_intoTheListedBridgeCall() public {
        address token = _coin();
        uint256 pot = vault.coinOwed(token);
        bytes memory data = _data(bytes32("order-1"));
        vm.expectEmit(true, true, true, true, address(vault));
        emit LeafFeeVault.Paid(token, LeafFeeVault.Role.Crosschain, address(escrow), pot);
        vm.expectEmit(true, true, true, true, address(escrow));
        emit CrosschainReleased(token, 0, pot, DEST_CHAIN, abi.encodePacked(destWallet), address(bridge), data);
        vm.prank(distributor);
        escrow.releaseCrosschain(token, pot, address(bridge), data, 0);
        assertEq(bridge.received(), pot, "the bridge took all of it");
        assertEq(bridge.lastId(), bytes32("order-1"));
        assertEq(vault.coinOwed(token), 0);
        assertEq(vault.potNonce(token), 1);
        assertEq(address(escrow).balance, 0, "nothing stays in the escrow");
        assertEq(_vaultClaims(), vault.totalOwed(NATIVE));
    }

    /// @notice A release that landed cannot run again; a partial one leaves the rest for the next nonce.
    function test_release_replayRefused() public {
        address token = _coin();
        uint256 pot = vault.coinOwed(token);
        vm.startPrank(distributor);
        escrow.releaseCrosschain(token, pot / 2, address(bridge), _data(bytes32("a")), 0);
        vm.expectRevert(LeafFeeVault.StaleNonce.selector);
        escrow.releaseCrosschain(token, pot / 2, address(bridge), _data(bytes32("a")), 0);
        vm.expectRevert(LeafFeeVault.StaleNonce.selector);
        escrow.releaseCrosschain(token, pot / 2, address(bridge), _data(bytes32("a")), 2);
        escrow.releaseCrosschain(token, pot - pot / 2, address(bridge), _data(bytes32("b")), 1);
        vm.stopPrank();
        assertEq(bridge.received(), pot);
        assertEq(vault.potNonce(token), 2);
    }

    function test_release_onlyTheDistributor() public {
        address token = _coin();
        address[5] memory others = [admin, attester, creator, attacker, platform];
        for (uint256 i; i < others.length; ++i) {
            vm.prank(others[i]);
            vm.expectRevert(LeafEscrow.NotDistributor.selector);
            escrow.releaseCrosschain(token, 1, address(bridge), _data(0), 0);
        }
    }

    function test_release_onlyTheListedTargetSelectorAndLength() public {
        address token = _coin();
        MockBridge unlisted = new MockBridge();
        vm.startPrank(distributor);
        vm.expectRevert(LeafEscrow.BridgeCallNotAllowed.selector);
        escrow.releaseCrosschain(token, 1, address(unlisted), _data(0), 0);
        vm.expectRevert(LeafEscrow.BridgeCallNotAllowed.selector);
        escrow.releaseCrosschain(
            token, 1, address(bridge), abi.encodeWithSelector(MockBridge.other.selector, address(escrow), bytes32(0)), 0
        );
        vm.expectRevert(LeafEscrow.BridgeCallNotAllowed.selector);
        escrow.releaseCrosschain(token, 1, address(bridge), bytes.concat(_data(0), bytes1(0)), 0); // too long
        vm.expectRevert(LeafEscrow.BridgeCallNotAllowed.selector);
        escrow.releaseCrosschain(token, 1, address(bridge), abi.encodePacked(SEL), 0); // too short
        vm.expectRevert(LeafEscrow.BridgeCallNotAllowed.selector);
        escrow.releaseCrosschain(token, 1, address(bridge), "", 0);
        vm.expectRevert(LeafEscrow.NothingToClaim.selector);
        escrow.releaseCrosschain(token, 0, address(bridge), _data(0), 0);
        uint256 tooMuch = vault.coinOwed(token) + 1;
        vm.expectRevert(LeafFeeVault.AmountTooHigh.selector);
        escrow.releaseCrosschain(token, tooMuch, address(bridge), _data(0), 0);
        vm.stopPrank();
        assertEq(vault.potNonce(token), 0, "nothing moved");
    }

    function test_release_onlyCrosschainCoins() public {
        address token = _launchOpts(creator, TAX, 0, _typed(LaunchType.Bagwork));
        _skipSniperWindow(token);
        _buy(traders[0], token, 1 ether);
        vm.prank(distributor);
        vm.expectRevert(LeafEscrow.WrongLaunchType.selector);
        escrow.releaseCrosschain(token, 1, address(bridge), _data(0), 0);
    }

    /// @notice A failed or refunding bridge changes nothing, so the release can simply be sent again.
    function test_release_failingBridgeChangesNothing() public {
        address token = _coin();
        uint256 pot = vault.coinOwed(token);
        bridge.setMode(MockBridge.Mode.Revert);
        vm.prank(distributor);
        vm.expectRevert(LeafEscrow.BridgeCallFailed.selector);
        escrow.releaseCrosschain(token, pot, address(bridge), _data(0), 0);
        bridge.setMode(MockBridge.Mode.Refund);
        vm.prank(distributor);
        vm.expectRevert(LeafEscrow.TransferMismatch.selector);
        escrow.releaseCrosschain(token, pot, address(bridge), _data(0), 0);
        assertEq(vault.coinOwed(token), pot);
        assertEq(vault.potNonce(token), 0);
        bridge.setMode(MockBridge.Mode.Take);
        vm.prank(distributor);
        escrow.releaseCrosschain(token, pot, address(bridge), _data(0), 0);
        assertEq(bridge.received(), pot);
    }

    /// @notice No other path: the distributor cannot withdraw it, credit it to accounts, or settle it as a Person pot.
    function test_noOtherWayOut() public {
        address token = _coin();
        address[] memory to = new address[](1);
        uint256[] memory amt = new uint256[](1);
        to[0] = attacker;
        amt[0] = 1;
        vm.prank(distributor);
        vm.expectRevert(LeafFeeVault.WrongLaunchType.selector);
        vault.withdrawPot(token, to, amt, 0);
        bytes32[] memory acc = new bytes32[](1);
        acc[0] = keccak256("x");
        vm.prank(distributor);
        vm.expectRevert(LeafEscrow.WrongLaunchType.selector);
        escrow.creditAccounts(token, acc, amt, 0);
        vm.expectRevert(LeafEscrow.WrongLaunchType.selector);
        escrow.settlePerson(token);
        vm.prank(distributor);
        vm.expectRevert(LeafFeeVault.WrongLaunchType.selector);
        vault.buyback(token, 1, 1, block.timestamp, 0);
    }

    // ---------------------------------------------------------------------
    // Bridge list
    // ---------------------------------------------------------------------

    function test_setBridgeCall_adminOnly_contractsOnly_delist() public {
        MockBridge b2 = new MockBridge();
        vm.prank(attacker);
        vm.expectRevert(LeafEscrow.NotAuthorized.selector);
        escrow.setBridgeCall(address(b2), SEL, LEN);
        vm.prank(distributor);
        vm.expectRevert(LeafEscrow.NotAuthorized.selector);
        escrow.setBridgeCall(address(b2), SEL, LEN);
        vm.startPrank(admin);
        vm.expectRevert(LeafEscrow.NotAContract.selector);
        escrow.setBridgeCall(makeAddr("eoa"), SEL, LEN);
        vm.expectRevert(LeafEscrow.NotAContract.selector);
        escrow.setBridgeCall(address(b2), SEL, 3);
        escrow.setBridgeCall(address(b2), SEL, LEN);
        assertEq(escrow.bridgeCallLength(address(b2), SEL), LEN);
        escrow.setBridgeCall(address(bridge), SEL, 0); // delist
        vm.stopPrank();
        address token = _coin();
        vm.prank(distributor);
        vm.expectRevert(LeafEscrow.BridgeCallNotAllowed.selector);
        escrow.releaseCrosschain(token, 1, address(bridge), _data(0), 0);
        vm.prank(distributor);
        escrow.releaseCrosschain(token, 1, address(b2), _data(0), 0);
        assertEq(b2.received(), 1);
    }

    // ---------------------------------------------------------------------
    // Conservation
    // ---------------------------------------------------------------------

    /// @notice Every unit of the fee ends with its recipients: platform + hot + bridged + claimed == fee.
    function testFuzz_conservation(uint96 amount, uint16 claimBps) public {
        address token = _launchOpts(creator, TAX, 0, _optionsFor(LaunchType.Crosschain));
        _skipSniperWindow(token);
        uint256 gross = bound(amount, 1e6, 50 ether);
        vm.deal(traders[0], gross);
        uint256 c0 = _vaultClaims();
        _buy(traders[0], token, gross);
        uint256 fee = _vaultClaims() - c0;
        uint256 pot = vault.coinOwed(token);
        uint256 claimed = pot * bound(claimBps, 0, 10_000) / 10_000;
        if (claimed != 0) {
            vm.prank(creator);
            vault.claimCreatorAmount(token, claimed, makeAddr("creatorSink"));
        }
        if (pot - claimed != 0) {
            uint256 nonce = vault.potNonce(token);
            vm.prank(distributor);
            escrow.releaseCrosschain(token, pot - claimed, address(bridge), _data(0), nonce);
        }
        uint256 pb = platform.balance;
        uint256 hb = hot.balance;
        vault.sweep(_one(token));
        vault.sweepHot(_one(token));
        assertEq(
            (platform.balance - pb) + (hot.balance - hb) + bridge.received() + makeAddr("creatorSink").balance,
            fee,
            "platform + hot + coin == fee"
        );
        assertEq(_vaultClaims(), 0);
        assertEq(address(escrow).balance, 0);
    }
}
