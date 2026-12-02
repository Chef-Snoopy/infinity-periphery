// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Currency} from "infinity-core/src/types/Currency.sol";
import {PoolKey} from "infinity-core/src/types/PoolKey.sol";
import {PoolId} from "infinity-core/src/types/PoolId.sol";
import {BalanceDelta} from "infinity-core/src/types/BalanceDelta.sol";
import {IVault} from "infinity-core/src/interfaces/IVault.sol";
import {Vault} from "infinity-core/src/Vault.sol";
import {IHooks} from "infinity-core/src/interfaces/IHooks.sol";
import {ICLPoolManager} from "infinity-core/src/pool-cl/interfaces/ICLPoolManager.sol";
import {CLPoolManager} from "infinity-core/src/pool-cl/CLPoolManager.sol";
import {Tick} from "infinity-core/src/pool-cl/libraries/Tick.sol";
import {TickMath} from "infinity-core/src/pool-cl/libraries/TickMath.sol";
import {CLPoolManagerRouter} from "infinity-core/test/pool-cl/helpers/CLPoolManagerRouter.sol";
import {LiquidityAmounts} from "infinity-core/test/pool-cl/helpers/LiquidityAmounts.sol";
import {TokenFixture} from "../helpers/TokenFixture.sol";
import {ICLReservesLens} from "../../src/pool-cl/interfaces/ICLReservesLens.sol";
import {ICLHookStats} from "../../src/pool-cl/interfaces/ICLHookStats.sol";
import {CLReservesLens} from "../../src/pool-cl/lens/CLReservesLens.sol";

contract MockStatsHook is ICLHookStats {
    uint16 public bitmap;
    address public hookOverride;
    uint256 public r0;
    uint256 public r1;
    uint256 public e0;
    uint256 public e1;
    bool public supportsStats = true;

    constructor(uint16 _bitmap) {
        bitmap = _bitmap;
    }

    function set(uint256 _r0, uint256 _r1, uint256 _e0, uint256 _e1) external {
        (r0, r1, e0, e1) = (_r0, _r1, _e0, _e1);
    }

    function setSupportsStats(bool v) external {
        supportsStats = v;
    }

    function setHookOverride(address h) external {
        hookOverride = h;
    }

    function getHooksRegistrationBitmap() external view returns (uint16) {
        return bitmap;
    }

    function supportsInterface(bytes4 interfaceId) external view returns (bool) {
        return
            interfaceId == type(IERC165).interfaceId || (supportsStats && interfaceId == type(ICLHookStats).interfaceId);
    }

    function hook() external view returns (address) {
        return hookOverride == address(0) ? address(this) : hookOverride;
    }

    function getReserves(PoolKey calldata) external view returns (uint256, uint256) {
        return (r0, r1);
    }

    function getEffectiveLiquidity(PoolKey calldata) external view returns (uint256, uint256) {
        return (e0, e1);
    }
}

contract CLReservesLensTest is TokenFixture, Test {
    struct Position {
        int24 lower;
        int24 upper;
        uint128 liquidity;
    }

    IVault vault;
    ICLPoolManager poolManager;
    CLPoolManagerRouter router;
    CLReservesLens lens;

    PoolKey key; // tickSpacing 10, price 1
    Position[] positions;

    function setUp() public {
        vault = new Vault();
        poolManager = new CLPoolManager(vault);
        vault.registerApp(address(poolManager));

        initializeTokens();
        MockERC20(Currency.unwrap(currency0)).mint(address(this), 1e36);
        MockERC20(Currency.unwrap(currency1)).mint(address(this), 1e36);
        MockERC20(Currency.unwrap(currency2)).mint(address(this), 1e36);

        router = new CLPoolManagerRouter(vault, poolManager);
        IERC20(Currency.unwrap(currency0)).approve(address(router), type(uint256).max);
        IERC20(Currency.unwrap(currency1)).approve(address(router), type(uint256).max);
        IERC20(Currency.unwrap(currency2)).approve(address(router), type(uint256).max);

        key = _key(address(0), 0, 10, 3000);
        poolManager.initialize(key, TickMath.getSqrtRatioAtTick(0));

        lens = new CLReservesLens();
    }

    // ---------------------------------------------------------------- helpers

    function _key(address hook, uint16 bitmap, int24 tickSpacing, uint24 fee) internal view returns (PoolKey memory) {
        return PoolKey({
            currency0: currency0,
            currency1: currency1,
            hooks: IHooks(hook),
            poolManager: poolManager,
            fee: fee,
            parameters: bytes32(uint256(uint24(tickSpacing)) << 16 | uint256(bitmap))
        });
    }

    function _add(PoolKey memory k, int24 lower, int24 upper, uint128 liquidity)
        internal
        returns (uint256 amount0, uint256 amount1)
    {
        (BalanceDelta delta,) = router.modifyPosition(
            k,
            ICLPoolManager.ModifyLiquidityParams({
                tickLower: lower, tickUpper: upper, liquidityDelta: int256(uint256(liquidity)), salt: bytes32(0)
            }),
            ""
        );
        amount0 = uint256(uint128(-delta.amount0()));
        amount1 = uint256(uint128(-delta.amount1()));
        positions.push(Position(lower, upper, liquidity));
    }

    function _swap(PoolKey memory k, bool zeroForOne, int256 amountSpecified) internal {
        router.swap(
            k,
            ICLPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amountSpecified,
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_RATIO + 1 : TickMath.MAX_SQRT_RATIO - 1
            }),
            CLPoolManagerRouter.SwapTestSettings({withdrawTokens: true, settleUsingTransfer: true}),
            ""
        );
    }

    /// @dev Independent per-position reference using LiquidityAmounts (rounds down per position)
    function _reference(PoolKey memory k) internal view returns (uint256 amount0, uint256 amount1) {
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(k.toId());
        for (uint256 i; i < positions.length; i++) {
            (uint256 a0, uint256 a1) = LiquidityAmounts.getAmountsForLiquidity(
                sqrtPriceX96,
                TickMath.getSqrtRatioAtTick(positions[i].lower),
                TickMath.getSqrtRatioAtTick(positions[i].upper),
                positions[i].liquidity
            );
            amount0 += a0;
            amount1 += a1;
        }
    }

    function _paged(PoolKey memory k, uint32 maxReads) internal view returns (ICLReservesLens.PoolTVL memory result) {
        bytes memory cursor;
        bool done;
        uint256 pages;
        while (!done) {
            (result, cursor, done) = lens.getPoolTVLPaged(k, address(0), cursor, maxReads);
            pages++;
            require(pages < 10_000, "too many pages");
        }
    }

    // ---------------------------------------------------------------- core amounts

    function test_emptyPool() public view {
        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(key);
        assertEq(r.coreAmount0, 0);
        assertEq(r.coreAmount1, 0);
        assertEq(r.activeLiquidity, 0);
        assertEq(r.sqrtPriceX96, TickMath.getSqrtRatioAtTick(0));
        assertEq(r.tick, 0);
        assertEq(r.blockNumber, block.number);
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.NO_HOOK));
    }

    function test_singleInRangePosition_matchesDeposit() public {
        (uint256 d0, uint256 d1) = _add(key, -300, 300, 10 ether);
        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(key);
        // deposits round up, lens rounds down
        assertApproxEqAbs(r.coreAmount0, d0, 1);
        assertApproxEqAbs(r.coreAmount1, d1, 1);
        assertLe(r.coreAmount0, d0);
        assertLe(r.coreAmount1, d1);
        assertEq(r.activeLiquidity, 10 ether);
    }

    function test_mixedPositions_matchDepositsAndReference() public {
        uint256 total0;
        uint256 total1;
        (uint256 a, uint256 b) = _add(key, -300, 300, 10 ether);
        (total0, total1) = (total0 + a, total1 + b);
        (a, b) = _add(key, -1000, -100, 3 ether); // below price: token1 only
        (total0, total1) = (total0 + a, total1 + b);
        (a, b) = _add(key, 200, 5000, 7 ether); // above price: token0 only
        (total0, total1) = (total0 + a, total1 + b);
        (a, b) = _add(key, -300, 300, 1 ether); // overlap same ticks
        (total0, total1) = (total0 + a, total1 + b);
        (a, b) = _add(key, TickMath.minUsableTick(10), TickMath.maxUsableTick(10), 1 ether); // full range
        (total0, total1) = (total0 + a, total1 + b);

        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(key);
        assertApproxEqAbs(r.coreAmount0, total0, positions.length);
        assertApproxEqAbs(r.coreAmount1, total1, positions.length);

        (uint256 ref0, uint256 ref1) = _reference(key);
        assertApproxEqAbs(r.coreAmount0, ref0, positions.length);
        assertApproxEqAbs(r.coreAmount1, ref1, positions.length);
    }

    function test_afterSwaps_matchesReference() public {
        _add(key, -300, 300, 10 ether);
        _add(key, -1000, -100, 3 ether);
        _add(key, 200, 5000, 7 ether);
        _add(key, TickMath.minUsableTick(10), TickMath.maxUsableTick(10), 1 ether);

        _swap(key, false, -0.5 ether); // push price up across tick 200
        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(key);
        (uint256 ref0, uint256 ref1) = _reference(key);
        assertApproxEqAbs(r.coreAmount0, ref0, positions.length);
        assertApproxEqAbs(r.coreAmount1, ref1, positions.length);
        assertEq(r.activeLiquidity, poolManager.getLiquidity(key.toId()));
        assertGt(r.tick, 200);

        _swap(key, true, -2 ether); // push price down across -100
        r = lens.getPoolTVL(key);
        (ref0, ref1) = _reference(key);
        assertApproxEqAbs(r.coreAmount0, ref0, positions.length);
        assertApproxEqAbs(r.coreAmount1, ref1, positions.length);
        assertLt(r.tick, -100);
    }

    function test_tickSpacingOne_fullScan() public {
        PoolKey memory k = _key(address(0), 0, 1, 500);
        poolManager.initialize(k, TickMath.getSqrtRatioAtTick(-7));
        (uint256 d0, uint256 d1) = _add(k, -50, 33, 5 ether);
        uint256 gasBefore = gasleft();
        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(k);
        emit log_named_uint("getPoolTVL gas (tickSpacing 1)", gasBefore - gasleft());
        assertApproxEqAbs(r.coreAmount0, d0, 1);
        assertApproxEqAbs(r.coreAmount1, d1, 1);
    }

    function test_maxTickSpacing() public {
        int24 ts = TickMath.MAX_TICK_SPACING;
        PoolKey memory k = _key(address(0), 0, ts, 500);
        poolManager.initialize(k, TickMath.getSqrtRatioAtTick(0));
        (uint256 d0, uint256 d1) = _add(k, TickMath.minUsableTick(ts), TickMath.maxUsableTick(ts), 5 ether);
        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(k);
        assertApproxEqAbs(r.coreAmount0, d0, 1);
        assertApproxEqAbs(r.coreAmount1, d1, 1);
    }

    function test_revert_poolNotInitialized() public {
        PoolKey memory k = _key(address(0), 0, 60, 3000);
        vm.expectRevert(abi.encodeWithSelector(ICLReservesLens.PoolNotInitialized.selector, k.toId()));
        lens.getPoolTVL(k);
    }

    function test_revert_invalidTickSpacing() public {
        PoolKey memory k = _key(address(0), 0, 0, 3000);
        vm.expectRevert(abi.encodeWithSelector(ICLReservesLens.InvalidTickSpacing.selector, int24(0)));
        lens.getPoolTVL(k);
    }

    // ---------------------------------------------------------------- populated ticks / storage layout

    function test_getPopulatedTicksInWord_matchesPoolManager() public {
        _add(key, -300, 300, 10 ether);
        _add(key, -1000, -100, 3 ether);
        _add(key, -2550, -10, 2 ether);

        // compressed ticks -255, -100, -30, -10, -1 all live in word -1
        ICLReservesLens.PopulatedTick[] memory ticks = lens.getPopulatedTicksInWord(key, -1);
        assertEq(ticks.length, 5);
        int24[5] memory expected = [int24(-2550), -1000, -300, -100, -10];
        for (uint256 i; i < ticks.length; i++) {
            assertEq(ticks[i].tick, expected[i]);
            Tick.Info memory info = poolManager.getPoolTickInfo(key.toId(), ticks[i].tick);
            assertEq(ticks[i].liquidityGross, info.liquidityGross);
            assertEq(ticks[i].liquidityNet, info.liquidityNet);
        }
        ICLReservesLens.PopulatedTick[] memory word0 = lens.getPopulatedTicksInWord(key, 0);
        assertEq(word0.length, 1);
        assertEq(word0[0].tick, 300);
    }

    // ---------------------------------------------------------------- paging

    function test_paged_matchesFull() public {
        _add(key, -300, 300, 10 ether);
        _add(key, -1000, -100, 3 ether);
        _add(key, 200, 5000, 7 ether);
        _add(key, TickMath.minUsableTick(10), TickMath.maxUsableTick(10), 1 ether);
        _swap(key, false, -0.3 ether);

        ICLReservesLens.PoolTVL memory full = lens.getPoolTVL(key);
        uint32[4] memory budgets = [uint32(2), 3, 17, 0];
        for (uint256 i; i < budgets.length; i++) {
            ICLReservesLens.PoolTVL memory paged = _paged(key, budgets[i]);
            assertEq(paged.coreAmount0, full.coreAmount0);
            assertEq(paged.coreAmount1, full.coreAmount1);
            assertEq(paged.activeLiquidity, full.activeLiquidity);
        }
    }

    function test_paged_revert_invalidBudget() public {
        vm.expectRevert(abi.encodeWithSelector(ICLReservesLens.InvalidScanBudget.selector, uint32(1)));
        lens.getPoolTVLPaged(key, address(0), "", 1);
        vm.expectRevert(abi.encodeWithSelector(ICLReservesLens.InvalidScanBudget.selector, uint32(4097)));
        lens.getPoolTVLPaged(key, address(0), "", 4097);
    }

    function test_paged_revert_cursorMismatches() public {
        _add(key, -300, 300, 10 ether);
        (,, bool done) = lens.getPoolTVLPaged(key, address(0), "", 2);
        assertFalse(done);
        (, bytes memory cursor,) = lens.getPoolTVLPaged(key, address(0), "", 2);

        // different pool
        PoolKey memory other = _key(address(0), 0, 10, 500);
        poolManager.initialize(other, TickMath.getSqrtRatioAtTick(0));
        vm.expectRevert(ICLReservesLens.CursorContextMismatch.selector);
        lens.getPoolTVLPaged(other, address(0), cursor, 2);

        // bad length
        vm.expectRevert(ICLReservesLens.InvalidCursor.selector);
        lens.getPoolTVLPaged(key, address(0), abi.encode(uint256(1)), 2);

        // state drift within the same block
        _swap(key, true, -0.1 ether);
        vm.expectRevert(ICLReservesLens.CursorStateMismatch.selector);
        lens.getPoolTVLPaged(key, address(0), cursor, 2);

        // different block
        vm.roll(block.number + 1);
        vm.expectRevert(
            abi.encodeWithSelector(ICLReservesLens.CursorBlockMismatch.selector, block.number - 1, block.number)
        );
        lens.getPoolTVLPaged(key, address(0), cursor, 2);
    }

    // ---------------------------------------------------------------- batch

    function test_batch() public {
        _add(key, -300, 300, 10 ether);
        PoolKey memory other = _key(address(0), 0, 60, 500);
        poolManager.initialize(other, TickMath.getSqrtRatioAtTick(600));
        _add(other, 0, 1200, 4 ether);

        PoolKey[] memory keys = new PoolKey[](2);
        keys[0] = key;
        keys[1] = other;
        ICLReservesLens.PoolTVL[] memory results = lens.getPoolTVLBatch(keys);
        assertEq(results.length, 2);
        assertEq(results[0].coreAmount0, lens.getPoolTVL(key).coreAmount0);
        assertEq(results[1].coreAmount1, lens.getPoolTVL(other).coreAmount1);

        vm.expectRevert(ICLReservesLens.InputLengthMismatch.selector);
        lens.getPoolTVLBatch(keys, new address[](1));
    }

    // ---------------------------------------------------------------- hooks

    function _hookPool(uint16 bitmap) internal returns (MockStatsHook hook, PoolKey memory k) {
        hook = new MockStatsHook(bitmap);
        k = _key(address(hook), bitmap, 10, 3000);
        poolManager.initialize(k, TickMath.getSqrtRatioAtTick(0));
        _add(k, -600, 600, 1 ether);
    }

    function test_hookStats_direct() public {
        (MockStatsHook hook, PoolKey memory k) = _hookPool(0);
        hook.set(100, 200, 50, 60);
        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(k);
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.DIRECT));
        assertEq(r.statsProvider, address(hook));
        assertEq(r.hookReserves0, 100);
        assertEq(r.hookReserves1, 200);
        assertEq(r.hookEffective0, 50);
        assertEq(r.hookEffective1, 60);
        assertGt(r.coreAmount0, 0);
    }

    function test_hookStats_notSupported() public {
        (MockStatsHook hook, PoolKey memory k) = _hookPool(0);
        hook.setSupportsStats(false);
        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(k);
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.NOT_SUPPORTED));
    }

    function test_hookStats_external_and_invalidProvider() public {
        (, PoolKey memory k) = _hookPool(0);
        MockStatsHook provider = new MockStatsHook(0);
        provider.set(10, 10, 1, 1);

        // provider reports a different hook
        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(k, address(provider));
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.INVALID_PROVIDER));

        provider.setHookOverride(address(k.hooks));
        r = lens.getPoolTVL(k, address(provider));
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.EXTERNAL));
        assertEq(r.statsProvider, address(provider));
        assertEq(r.hookReserves0, 10);
    }

    function test_hookStats_invalidResponse() public {
        (MockStatsHook hook, PoolKey memory k) = _hookPool(0);
        hook.set(1, 1, 2, 0); // effective > reserves
        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(k);
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.INVALID_RESPONSE));
        assertEq(r.hookReserves0, 0);
        assertEq(r.hookEffective0, 0);
    }

    function test_hookPermissions_customAccounting() public {
        // afterSwap (7) + afterSwapReturnsDelta (11): never invoked by liquidity ops
        uint16 bitmap = uint16((1 << 7) | (1 << 11));
        (, PoolKey memory k) = _hookPool(bitmap);
        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(k);
        assertEq(r.hookPermissions, bitmap);
        assertTrue(r.hasCustomAccounting);

        (, PoolKey memory k2) = _hookPool(uint16(1 << 7));
        r = lens.getPoolTVL(k2);
        assertEq(r.hookPermissions, uint16(1 << 7));
        assertFalse(r.hasCustomAccounting);
    }

    // ---------------------------------------------------------------- fuzz

    function testFuzz_matchesReference(int24 lower, int24 upper, uint128 liquidity, int24 priceTick) public {
        int24 minT = TickMath.minUsableTick(10);
        int24 maxT = TickMath.maxUsableTick(10);
        lower = int24(bound(lower, minT, maxT - 10)) / 10 * 10;
        upper = int24(bound(upper, lower + 10, maxT)) / 10 * 10;
        if (upper <= lower) upper = lower + 10;
        liquidity = uint128(bound(liquidity, 1e6, 1e24));
        priceTick = int24(bound(priceTick, -200_000, 200_000));

        PoolKey memory k = _key(address(0), 0, 10, 100);
        poolManager.initialize(k, TickMath.getSqrtRatioAtTick(priceTick));
        _add(k, lower, upper, liquidity);
        _add(k, -300, 300, 1 ether);

        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(k);
        (uint256 ref0, uint256 ref1) = _reference(k);
        assertApproxEqAbs(r.coreAmount0, ref0, 2);
        assertApproxEqAbs(r.coreAmount1, ref1, 2);
    }
}
