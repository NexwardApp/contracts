// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {NexwardVault} from "../src/NexwardVault.sol";
import {NexwardLocker} from "../src/NexwardLocker.sol";
import {IPonsFactory, IPonsHook, IPonsEscrow} from "../src/interfaces/IPons.sol";

interface IPonsLaunch {
    struct Socials {
        string twitter;
        string telegram;
        string discord;
        string website;
        string farcaster;
    }

    struct TokenParams {
        string name;
        string symbol;
        string logo;
        string description;
        Socials socials;
        address creatorFeeRecipient;
        uint16 creatorTaxBps;
        bool buybackEnabled;
        bytes32 expectedEconomics;
        bytes32 salt;
    }

    function launchTokenInstant(
        TokenParams calldata params,
        uint256 launchConfigId,
        address pairToken,
        uint256 devBuyQuote,
        uint256 minDevBuyOut
    ) external payable returns (address token, uint256 positionId);
    function previewLaunchEconomics(uint256 launchConfigId, address pairToken) external view returns (bytes32);
    function launchFee() external view returns (uint256);
    function transferCreatorFeeRecipient(address token, address newRecipient) external;
    function setBuybackEnabled(address token, bool enabled) external;
}

interface IPonsSweep {
    function feeSweepOperator() external view returns (address);
    function sweepPoolFees(bytes32 poolId, uint256 minBuybackTokensOut) external;
    function pendingFees(bytes32 poolId, address currency) external view returns (uint256);
}

/// @notice The vault against the real Pons contracts on a fork of chain 4663: a coin launched through the Pons
/// factory with the vault as its fee recipient, real swaps in its Uniswap v4 pool, a fee sweep by the Pons operator,
/// then the claim, the weekly run and a locker's payout. Run with
/// `forge test --match-path test/Fork4663.t.sol --fork-url rh`; without a fork of 4663 every test is skipped.
contract Fork4663Test is Test {
    address internal constant FACTORY = 0x134216dE473810945cD63d6c874e7a5c42E64ced;
    address internal constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address internal constant EFF = 0x1ca9EB2a5C213d417269134b80111F57e1644105;

    IPonsLaunch internal factory = IPonsLaunch(FACTORY);
    PoolSwapTest internal router;
    NexwardVault internal vault;
    address internal creator = address(0xC2EA702);
    address internal alice = address(0xA11CE);
    address internal bob = address(0xB0B);
    uint256 internal clock;

    function setUp() public {
        if (block.chainid != 4663) return;
        clock = block.timestamp;
        router = new PoolSwapTest(IPoolManager(POOL_MANAGER));
        vault = new NexwardVault(IPonsFactory(FACTORY), EFF, address(this));
        vm.deal(creator, 10 ether);
        vm.deal(alice, 100 ether);
        vm.deal(bob, 100 ether);
    }

    function _warp(uint256 dt) internal {
        clock += dt;
        vm.warp(clock);
    }

    function _launch(address feeRecipient, bool buyback, bytes32 salt) internal returns (address coin) {
        IPonsLaunch.TokenParams memory p;
        p.name = "Nexward";
        p.symbol = "NEXWARD";
        p.creatorFeeRecipient = feeRecipient;
        p.buybackEnabled = buyback;
        p.expectedEconomics = factory.previewLaunchEconomics(0, address(0));
        p.salt = salt;
        uint256 fee = factory.launchFee();
        vm.prank(creator);
        (coin,) = factory.launchTokenInstant{value: fee}(p, 0, address(0), 0, 0);
        // past the opening seconds, when buys pay the snipe tax
        _warp(60);
    }

    function _key(address coin) internal view returns (PoolKey memory) {
        IPonsFactory.LaunchedToken memory l = IPonsFactory(FACTORY).getLaunchedToken(coin);
        return PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(coin),
            fee: l.poolFee,
            tickSpacing: l.tickSpacing,
            hooks: IHooks(IPonsFactory(FACTORY).hookOf(coin))
        });
    }

    function _buy(address who, address coin, uint256 ethIn) internal returns (uint256 got) {
        uint256 before = IERC20(coin).balanceOf(who);
        PoolKey memory key = _key(coin);
        vm.prank(who);
        router.swap{value: ethIn}(
            key,
            SwapParams({zeroForOne: true, amountSpecified: -int256(ethIn), sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        got = IERC20(coin).balanceOf(who) - before;
    }

    function _sell(address who, address coin, uint256 amount) internal returns (uint256 got) {
        uint256 before = who.balance;
        PoolKey memory key = _key(coin);
        vm.startPrank(who);
        IERC20(coin).approve(address(router), amount);
        router.swap(
            key,
            SwapParams({zeroForOne: false, amountSpecified: -int256(amount), sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        vm.stopPrank();
        got = who.balance - before;
    }

    /// @dev What the Pons operator does on its own schedule: moves the pool's pending fees into the escrow.
    function _sweep(address coin) internal {
        IPonsSweep hook = IPonsSweep(IPonsFactory(FACTORY).hookOf(coin));
        bytes32 id = keccak256(abi.encode(_key(coin)));
        vm.prank(hook.feeSweepOperator());
        hook.sweepPoolFees(id, 0);
    }

    function test_fork_walk() public {
        if (block.chainid != 4663) return;
        address coin = _launch(address(vault), false, keccak256("walk"));

        // fees earned before the bind wait in the escrow for the vault
        uint256 bought = _buy(alice, coin, 1 ether);
        assertGt(bought, 0, "the buy filled");
        _sweep(coin);
        address escrow = IPonsHook(IPonsFactory(FACTORY).hookOf(coin)).feeEscrow();
        uint256 owed = IPonsEscrow(escrow).balanceOf(address(vault));
        // 1% of the Ethereum side, 70% of it to the creator's fee recipient
        assertApproxEqAbs(owed, 0.007 ether, 1e9, "creator share of the first buy");

        vault.bind(coin);
        NexwardLocker locker = vault.locker();
        assertEq(address(vault.token()), coin);
        assertEq(vault.poolId(), keccak256(abi.encode(_key(coin))));
        assertEq(vault.feeRecipient(), address(vault));
        assertEq(vault.claimable(), owed);

        vault.collect();
        assertEq(vault.claimedTotal(), owed, "the escrow paid the vault");
        assertEq(IPonsEscrow(escrow).balanceOf(address(vault)), 0);
        assertEq(vault.potAccrued(), owed / 2);
        assertEq(vault.causeAccrued(), owed - owed / 2);

        // a sell pays its fee on the Ethereum side too
        uint256 out = _sell(alice, coin, bought / 2);
        _sweep(coin);
        uint256 owed2 = IPonsEscrow(escrow).balanceOf(address(vault));
        // the seller received 99% of the pool's payout; the creator share is 0.7% of the whole payout
        assertApproxEqRel(owed2, (out * 70) / 9900, 1e15, "creator share of the sell");

        // alice locks what she kept; the weekly run pays the cause and starts her stream
        uint256 kept = IERC20(coin).balanceOf(alice);
        vm.startPrank(alice);
        IERC20(coin).approve(address(locker), kept);
        locker.lock(kept);
        vm.stopPrank();

        uint256 effBefore = EFF.balance;
        vm.prank(bob);
        vault.weekly();
        uint256 total = owed + owed2;
        assertEq(vault.claimedTotal(), total);
        assertEq(EFF.balance - effBefore, vault.causePaidTotal(), "the cause received its half");
        assertEq(vault.causePaidTotal() + vault.potFundedTotal(), total, "every claimed wei went out");
        assertEq(vault.potFundedTotal(), owed / 2 + owed2 / 2);
        assertEq(address(vault).balance, 0);
        assertEq(vault.receipt(0).causePaid, vault.causePaidTotal());

        _warp(7 days);
        uint256 before = alice.balance;
        vm.prank(alice);
        locker.claim();
        assertApproxEqAbs(alice.balance - before, vault.potFundedTotal(), 1e6, "the only locker earned the pot");

        // unlock, wait, withdraw
        vm.prank(alice);
        locker.requestUnlock(kept);
        _warp(7 days);
        vm.prank(alice);
        locker.withdraw();
        assertEq(IERC20(coin).balanceOf(alice), kept);

        // the next week runs too
        _buy(bob, coin, 0.5 ether);
        _sweep(coin);
        vault.weekly();
        assertEq(vault.receiptCount(), 2);
        assertGt(vault.receipt(1).causePaid, 0);
    }

    /// A coin launched with its fees paid to the creator binds only after the creator points them at the vault.
    function test_fork_bindWaitsForTheFeeRecipient() public {
        if (block.chainid != 4663) return;
        address coin = _launch(address(0), false, keccak256("later"));
        vm.expectRevert(NexwardVault.FeesGoElsewhere.selector);
        vault.bind(coin);

        vm.prank(creator);
        factory.transferCreatorFeeRecipient(coin, address(vault));
        vault.bind(coin);
        assertEq(vault.feeRecipient(), address(vault));

        // from here the creator has no say over the fees: only the current recipient, the vault, could move them
        vm.prank(creator);
        vm.expectRevert();
        factory.transferCreatorFeeRecipient(coin, creator);
        vm.prank(creator);
        vm.expectRevert();
        factory.setBuybackEnabled(coin, true);
    }

    function test_fork_bindRefusesACoinWithBuybackOn() public {
        if (block.chainid != 4663) return;
        address coin = _launch(address(vault), true, keccak256("buyback"));
        vm.expectRevert(NexwardVault.BuybackOn.selector);
        vault.bind(coin);
    }

    /// Fees that are swept before the creator moves the recipient stay with the creator; everything not yet swept
    /// moves to the vault with the change.
    function test_fork_unsweptFeesMoveWithTheRecipient() public {
        if (block.chainid != 4663) return;
        address coin = _launch(address(0), false, keccak256("move"));
        _buy(alice, coin, 1 ether);
        vm.prank(creator);
        factory.transferCreatorFeeRecipient(coin, address(vault));
        _sweep(coin);
        address escrow = IPonsHook(IPonsFactory(FACTORY).hookOf(coin)).feeEscrow();
        assertApproxEqAbs(IPonsEscrow(escrow).balanceOf(address(vault)), 0.007 ether, 1e9, "the unswept fee came along");
        assertEq(IPonsEscrow(escrow).balanceOf(creator), 0);
    }
}
