// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { Deployers } from "v4-core/test/utils/Deployers.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { BalanceDelta } from "v4-core/types/BalanceDelta.sol";
import { LPFeeLibrary } from "v4-core/libraries/LPFeeLibrary.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { DynamicVolatilityFeeHook } from "../src/DynamicVolatilityFeeHook.sol";
import { HookMiner } from "./utils/HookMiner.sol";

contract DynamicVolatilityFeeHookTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;

    DynamicVolatilityFeeHook internal hook;
    PoolKey internal hookKey;
    PoolId internal hookId;

    address internal alice;

    event FeeUpdated(PoolId indexed poolId, uint24 fee);

    function setUp() public {
        alice = makeAddr("alice");

        deployFreshManagerAndRouters();
        (currency0, currency1) = deployMintAndApprove2Currencies();

        hook = _deployHook(address(manager));

        (hookKey, hookId) =
            initPool(currency0, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, SQRT_PRICE_1_1);

        modifyLiquidityRouter.modifyLiquidity(hookKey, LIQUIDITY_PARAMS, ZERO_BYTES);
    }

    // ---------------------------------------------------------------------
    // Deployment / permissions
    // ---------------------------------------------------------------------

    function testHookAddressHasRequiredFlags() public view {
        assertEq(uint160(address(hook)) & 0x3FFF, hook.REQUIRED_FLAGS(), "hook flags");
    }

    function testDeployAtInvalidAddressReverts() public {
        vm.expectRevert();
        new DynamicVolatilityFeeHook(manager, address(this));
    }

    function testInitializeStaticFeePoolReverts() public {
        // A pool that is not initialized with DYNAMIC_FEE_FLAG cannot use this hook.
        PoolKey memory staticKey = PoolKey({
            currency0: currency0, currency1: currency1, fee: 3000, tickSpacing: 60, hooks: IHooks(address(hook))
        });

        vm.expectRevert();
        manager.initialize(staticKey, SQRT_PRICE_1_1);
    }

    function testAfterInitializeSeedsState() public view {
        DynamicVolatilityFeeHook.VolatilityState memory s = hook.stateOf(hookId);
        assertTrue(s.initialized, "initialized");
        assertEq(s.lastSqrtPriceX96, SQRT_PRICE_1_1, "last price");
        assertEq(s.ewmaAbsReturn, 0, "ewma starts at zero");
        assertEq(hook.feeFor(hookId), hook.baseFee(), "initial fee");
    }

    // ---------------------------------------------------------------------
    // Access control
    // ---------------------------------------------------------------------

    function testBeforeSwapOnlyPoolManager() public {
        IPoolManager.SwapParams memory params = IPoolManager.SwapParams(true, -1, SQRT_PRICE_1_2);
        vm.expectRevert(DynamicVolatilityFeeHook.NotPoolManager.selector);
        hook.beforeSwap(address(this), hookKey, params, ZERO_BYTES);
    }

    function testAfterSwapOnlyPoolManager() public {
        IPoolManager.SwapParams memory params = IPoolManager.SwapParams(true, -1, SQRT_PRICE_1_2);
        vm.expectRevert(DynamicVolatilityFeeHook.NotPoolManager.selector);
        hook.afterSwap(address(this), hookKey, params, BalanceDelta.wrap(0), ZERO_BYTES);
    }

    function testAfterInitializeOnlyPoolManager() public {
        vm.expectRevert(DynamicVolatilityFeeHook.NotPoolManager.selector);
        hook.afterInitialize(address(this), hookKey, SQRT_PRICE_1_1, 0);
    }

    // ---------------------------------------------------------------------
    // Volatility -> fee behaviour
    // ---------------------------------------------------------------------

    function testVolatileSwapRaisesFee() public {
        uint24 before = hook.feeFor(hookId);
        assertEq(before, hook.baseFee(), "calm fee == base fee");

        swap(hookKey, true, -1e15, ZERO_BYTES);

        assertGt(hook.volatilityOf(hookId), 0, "volatility observed");

        uint24 post = hook.feeFor(hookId);
        assertGt(post, before, "fee increases with volatility");
        assertLe(post, hook.maxFee(), "fee respects max");
    }

    function testSwapEmitsVolatilityAdjustedFee() public {
        // First swap sees an empty EWMA, so it uses the base fee.
        vm.recordLogs();
        swap(hookKey, true, -1e14, ZERO_BYTES);
        (uint24 firstFee, bool found) = _feeFromLogs(vm.getRecordedLogs(), hookId);
        assertTrue(found, "fee event emitted");
        assertEq(firstFee, hook.baseFee(), "first swap fee");

        // A larger swap builds volatility, so the next swap pays more.
        swap(hookKey, true, -1e15, ZERO_BYTES);

        vm.recordLogs();
        swap(hookKey, false, -1e14, ZERO_BYTES);
        (uint24 secondFee, bool found2) = _feeFromLogs(vm.getRecordedLogs(), hookId);
        assertTrue(found2, "fee event emitted");
        assertGt(secondFee, hook.baseFee(), "later swap fee includes volatility premium");
        assertLe(secondFee, hook.maxFee(), "fee respects max");
    }

    function testFeeDecaysToBaseFee() public {
        swap(hookKey, true, -1e15, ZERO_BYTES);
        assertGt(hook.feeFor(hookId), hook.baseFee(), "premium active");

        vm.warp(block.timestamp + hook.decayWindow());

        assertEq(hook.volatilityOf(hookId), 0, "volatility fully decayed");
        assertEq(hook.feeFor(hookId), hook.baseFee(), "fee back to base");
    }

    function testFeeClampedToMax() public {
        hook.setFeeBounds(500, 100, 800);

        swap(hookKey, true, -1e17, ZERO_BYTES);

        assertEq(hook.feeFor(hookId), 800, "fee clipped at max");
    }

    function testMultiplierZeroDisablesPremium() public {
        hook.setVolatilityMultiplier(0);

        swap(hookKey, true, -1e15, ZERO_BYTES);

        assertGt(hook.volatilityOf(hookId), 0, "volatility still tracked");
        assertEq(hook.feeFor(hookId), hook.baseFee(), "no fee premium");
    }

    function testAlphaZeroFreezesEwma() public {
        hook.setAlpha(0);

        swap(hookKey, true, -1e15, ZERO_BYTES);

        assertEq(hook.volatilityOf(hookId), 0, "ewma unchanged");
    }

    function testPoolsTrackVolatilityIndependently() public {
        (PoolKey memory key2, PoolId id2) =
            initPool(currency0, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 30, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(
            key2,
            IPoolManager.ModifyLiquidityParams({ tickLower: -120, tickUpper: 120, liquidityDelta: 1e18, salt: 0 }),
            ZERO_BYTES
        );

        uint24 fee2Before = hook.feeFor(id2);

        swap(hookKey, true, -1e15, ZERO_BYTES);

        assertGt(hook.feeFor(hookId), hook.baseFee(), "pool 1 repriced");
        assertEq(hook.feeFor(id2), fee2Before, "pool 2 untouched");
    }

    function testClampFee() public view {
        assertEq(hook.clampFee(0), hook.minFee(), "below min");
        assertEq(hook.clampFee(500), 500, "inside bounds");
        assertEq(hook.clampFee(type(uint64).max), hook.maxFee(), "above max");
    }

    function testAbsReturnSymmetric() public pure {
        // A 1% up move and a 1% down move should produce the same observation.
        uint160 p0 = SQRT_PRICE_1_1;
        uint160 up = uint160(uint256(p0) + uint256(p0) / 100);
        uint160 down = uint160(uint256(p0) - uint256(p0) / 100);

        uint256 upObs = _observe(p0, up);
        uint256 downObs = _observe(p0, down);

        assertApproxEqAbs(upObs, downObs, 1, "symmetric observation");
        assertApproxEqRel(upObs, 0.01e18, 0.001e18, "~1% observation");
    }

    // ---------------------------------------------------------------------
    // Admin
    // ---------------------------------------------------------------------

    function testSetFeeBounds() public {
        hook.setFeeBounds(1000, 200, 20_000);
        assertEq(hook.baseFee(), 1000);
        assertEq(hook.minFee(), 200);
        assertEq(hook.maxFee(), 20_000);
    }

    function testSetFeeBoundsRejectsCeiling() public {
        vm.expectRevert(abi.encodeWithSelector(DynamicVolatilityFeeHook.FeeTooLarge.selector, uint24(1_000_001)));
        hook.setFeeBounds(500, 100, 1_000_001);
    }

    function testSetFeeBoundsRejectsInvertedBounds() public {
        vm.expectRevert(DynamicVolatilityFeeHook.InvalidFeeBounds.selector);
        hook.setFeeBounds(100, 500, 1_000);

        vm.expectRevert(DynamicVolatilityFeeHook.InvalidFeeBounds.selector);
        hook.setFeeBounds(2_000, 100, 1_000);
    }

    function testSetAlphaRejectsAboveWad() public {
        vm.expectRevert(DynamicVolatilityFeeHook.InvalidAlpha.selector);
        hook.setAlpha(1e18 + 1);
    }

    function testAdminOnlyOwner() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        hook.setFeeBounds(500, 100, 1_000);
    }

    function testOwnershipTransferIsTwoStep() public {
        address newOwner = makeAddr("newOwner");

        hook.transferOwnership(newOwner);
        assertEq(hook.owner(), address(this), "old owner retains control");
        assertEq(hook.pendingOwner(), newOwner, "pending owner recorded");

        vm.prank(newOwner);
        hook.acceptOwnership();

        assertEq(hook.owner(), newOwner, "ownership moved");
        assertEq(hook.pendingOwner(), address(0), "pending owner cleared");
    }

    function testOnlyPendingOwnerCanAcceptOwnership() public {
        address newOwner = makeAddr("newOwner");
        hook.transferOwnership(newOwner);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        hook.acceptOwnership();

        assertEq(hook.owner(), address(this), "ownership unchanged");
    }

    function testSetDecayWindow() public {
        hook.setDecayWindow(2 hours);
        assertEq(hook.decayWindow(), 2 hours);
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    function _deployHook(address manager_) internal returns (DynamicVolatilityFeeHook h) {
        bytes memory args = abi.encode(IPoolManager(manager_), address(this));
        (address expected, bytes32 salt) =
            HookMiner.find(address(this), 0x10C0, type(DynamicVolatilityFeeHook).creationCode, args);

        h = new DynamicVolatilityFeeHook{ salt: salt }(IPoolManager(manager_), address(this));
        require(address(h) == expected, "hook address mismatch");
    }

    function _feeFromLogs(Vm.Log[] memory logs, PoolId id) internal pure returns (uint24 fee, bool found) {
        bytes32 sig = keccak256("FeeUpdated(bytes32,uint24)");
        bytes32 want = PoolId.unwrap(id);
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 2 && logs[i].topics[0] == sig && logs[i].topics[1] == want) {
                fee = abi.decode(logs[i].data, (uint24));
                return (fee, true);
            }
        }
    }

    function _observe(uint160 from, uint160 to) internal pure returns (uint256) {
        uint256 diff = to > from ? uint256(to) - from : uint256(from) - to;
        return diff * 1e18 / from;
    }
}
