// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { Script, console2 } from "forge-std/Script.sol";
import { PoolManager } from "v4-core/PoolManager.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { LPFeeLibrary } from "v4-core/libraries/LPFeeLibrary.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { PoolSwapTest } from "../lib/v4-core/src/test/PoolSwapTest.sol";
import { PoolModifyLiquidityTest } from "../lib/v4-core/src/test/PoolModifyLiquidityTest.sol";
import { MockERC20 } from "solmate/src/test/utils/mocks/MockERC20.sol";
import { DynamicVolatilityFeeHook } from "../src/DynamicVolatilityFeeHook.sol";
import { HookMiner } from "../test/utils/HookMiner.sol";

/// @notice Narrated end-to-end demo of the dynamic volatility fee hook on a local chain.
///         Deploys a Uniswap v4 PoolManager, a hook-enabled dynamic-fee pool, adds liquidity,
///         executes swaps, and prints how volatility pushes the fee up and time pulls it down.
/// @dev Run against Anvil:
///
///   OWNER=0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266 \
///   forge script script/LocalDemo.s.sol:LocalDemo \
///     --rpc-url http://127.0.0.1:8545 \
///     --private-key 0xac0974... --broadcast -vv
contract LocalDemo is Script {
    using PoolIdLibrary for PoolKey;

    uint160 internal constant SQRT_PRICE_1_1 = 79228162514264337593543950336;
    uint24 internal constant DYNAMIC_FEE = LPFeeLibrary.DYNAMIC_FEE_FLAG;

    function run() external {
        address owner = vm.envAddress("OWNER");

        vm.startBroadcast();

        // 1. Core plumbing: PoolManager + the test routers that act as swappers/LPs.
        IPoolManager manager = new PoolManager(owner);
        PoolSwapTest swapRouter = new PoolSwapTest(manager);
        PoolModifyLiquidityTest lpRouter = new PoolModifyLiquidityTest(manager);

        // 2. Two demo ERC-20s, sorted so currency0 < currency1 as v4 requires.
        MockERC20 tokenA = new MockERC20("Demo Token A", "DTA", 18);
        MockERC20 tokenB = new MockERC20("Demo Token B", "DTB", 18);
        (MockERC20 token0, MockERC20 token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);

        token0.mint(owner, 1_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(lpRouter), type(uint256).max);
        token1.approve(address(lpRouter), type(uint256).max);
        token0.approve(address(swapRouter), type(uint256).max);
        token1.approve(address(swapRouter), type(uint256).max);

        // 3. Deploy the hook at a CREATE2 address whose low bits equal the required flags.
        bytes memory args = abi.encode(manager, owner);
        (address expected, bytes32 salt) =
            HookMiner.find(CREATE2_FACTORY, 0x10C0, type(DynamicVolatilityFeeHook).creationCode, args);
        (bool ok,) = CREATE2_FACTORY.call(
            abi.encodePacked(salt, abi.encodePacked(type(DynamicVolatilityFeeHook).creationCode, args))
        );
        require(ok, "CREATE2 deployment failed");
        DynamicVolatilityFeeHook hook = DynamicVolatilityFeeHook(expected);

        // 4. Create the dynamic-fee pool and seed it with liquidity.
        PoolKey memory key = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: DYNAMIC_FEE,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        PoolId id = key.toId();
        manager.initialize(key, SQRT_PRICE_1_1);
        lpRouter.modifyLiquidity(
            key,
            IPoolManager.ModifyLiquidityParams({
                tickLower: -120, tickUpper: 120, liquidityDelta: 1e18, salt: bytes32(0)
            }),
            ""
        );

        // 5. Narrate the fee response to volatility.
        console2.log("");
        console2.log("=== Dynamic volatility fee hook ===");
        console2.log("PoolManager:            ", address(manager));
        console2.log("DynamicVolatilityFeeHook:", address(hook));
        console2.log("hook flags (0x10C0 = 4288):", uint256(uint160(address(hook)) & 0x3FFF));
        console2.log("fee unit = hundredths of a bip (1_000_000 = 100%)");
        console2.log("base fee:                       ", uint256(hook.baseFee()));
        console2.log("fee before any swap (calm):     ", uint256(hook.feeFor(id)));

        // Swap 1: small sell, builds a little volatility.
        _swap(swapRouter, key, true, -1e15);
        console2.log("after 0.001 token0 sell, volatility (WAD):", hook.volatilityOf(id));
        console2.log("fee after swap 1 (raised):              ", uint256(hook.feeFor(id)));

        // Swap 2: larger sell, builds more volatility.
        _swap(swapRouter, key, true, -1e17);
        console2.log("after 0.1 token0 sell, volatility (WAD):", hook.volatilityOf(id));
        console2.log("fee after swap 2 (higher):             ", uint256(hook.feeFor(id)));

        // 6. A machine-readable footer so the shell driver can query the real chain.
        console2.log(string.concat("demo.hook=", vm.toString(address(hook))));
        console2.log(string.concat("demo.poolId=", vm.toString(PoolId.unwrap(id))));

        vm.stopBroadcast();
    }

    function _swap(PoolSwapTest router, PoolKey memory key, bool zeroForOne, int256 amount) internal {
        router.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amount,
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({ takeClaims: false, settleUsingBurn: false }),
            ""
        );
    }
}
