// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { Test } from "forge-std/Test.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { BalanceDelta } from "v4-core/types/BalanceDelta.sol";
import { LPFeeLibrary } from "v4-core/libraries/LPFeeLibrary.sol";
import { DynamicVolatilityFeeHook } from "../src/DynamicVolatilityFeeHook.sol";
import { HookMiner } from "./utils/HookMiner.sol";

/// @dev Minimal PoolManager stand-in that only needs to answer `extsload`, which is all the
///      hook uses to read a pool's sqrt price. Lets us feed pathological prices into the hook
///      without needing real liquidity.
contract MockPoolManager {
    bytes32 public slot0Data;

    function setSqrtPrice(uint160 sqrtPriceX96) external {
        slot0Data = bytes32(uint256(sqrtPriceX96));
    }

    function extsload(bytes32) external view returns (bytes32) {
        return slot0Data;
    }
}

contract DynamicVolatilityFeeHookHardeningTest is Test {
    using PoolIdLibrary for PoolKey;

    DynamicVolatilityFeeHook internal hook;
    MockPoolManager internal manager;
    PoolKey internal key;

    function setUp() public {
        manager = new MockPoolManager();
        hook = _deployHook(address(manager));

        key = PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(address(1)),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
    }

    /// @notice A near-zero starting price followed by a maximum price move used to overflow the
    ///         old EWMA blend. It must now saturate instead of reverting and bricking the pool.
    function testExtremePriceObservationDoesNotOverflow() public {
        vm.prank(address(manager));
        hook.afterInitialize(address(this), key, 1, 0);

        manager.setSqrtPrice(type(uint160).max);

        vm.prank(address(manager));
        hook.afterSwap(address(this), key, _swapParams(), BalanceDelta.wrap(0), "");

        PoolId id = key.toId();
        uint256 vol = hook.volatilityOf(id);
        assertGt(vol, 0, "volatility recorded");
        assertLe(vol, type(uint128).max, "volatility saturated");
        assertEq(hook.feeFor(id), hook.maxFee(), "fee clamped at max");
    }

    function testRepeatedExtremeMovesDoNotOverflow() public {
        vm.prank(address(manager));
        hook.afterInitialize(address(this), key, 1, 0);

        manager.setSqrtPrice(type(uint160).max);
        vm.prank(address(manager));
        hook.afterSwap(address(this), key, _swapParams(), BalanceDelta.wrap(0), "");

        manager.setSqrtPrice(1);
        vm.prank(address(manager));
        hook.afterSwap(address(this), key, _swapParams(), BalanceDelta.wrap(0), "");

        assertLe(hook.volatilityOf(key.toId()), type(uint128).max, "still bounded");
    }

    /// @notice A static-fee pool must be rejected at initialization; otherwise the fee override
    ///         would silently never apply.
    function testStaticFeePoolRejected() public {
        PoolKey memory staticKey = PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(address(1)),
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });

        vm.prank(address(manager));
        vm.expectRevert(DynamicVolatilityFeeHook.NotDynamicFeePool.selector);
        hook.afterInitialize(address(this), staticKey, 1, 0);
    }

    function testVolatilityMultiplierIsBounded() public {
        uint256 max = hook.MAX_VOLATILITY_MULTIPLIER();

        vm.expectRevert(abi.encodeWithSelector(DynamicVolatilityFeeHook.MultiplierTooLarge.selector, max + 1));
        hook.setVolatilityMultiplier(max + 1);

        hook.setVolatilityMultiplier(max);
        assertEq(hook.volatilityMultiplier(), max, "max accepted");
    }

    function testFuzzClampAlwaysWithinBounds(uint256 fee) public view {
        uint24 clamped = hook.clampFee(fee);
        assertGe(clamped, hook.minFee(), ">= min");
        assertLe(clamped, hook.maxFee(), "<= max");
    }

    function _swapParams() internal pure returns (IPoolManager.SwapParams memory) {
        return IPoolManager.SwapParams(true, -1e15, 0);
    }

    function _deployHook(address manager_) internal returns (DynamicVolatilityFeeHook h) {
        bytes memory args = abi.encode(IPoolManager(manager_), address(this));
        (address expected, bytes32 salt) =
            HookMiner.find(address(this), 0x10C0, type(DynamicVolatilityFeeHook).creationCode, args);

        h = new DynamicVolatilityFeeHook{ salt: salt }(IPoolManager(manager_), address(this));
        require(address(h) == expected, "hook address mismatch");
    }
}
