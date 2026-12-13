// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { BalanceDelta } from "v4-core/types/BalanceDelta.sol";
import { BeforeSwapDelta, BeforeSwapDeltaLibrary } from "v4-core/types/BeforeSwapDelta.sol";
import { Hooks } from "v4-core/libraries/Hooks.sol";
import { LPFeeLibrary } from "v4-core/libraries/LPFeeLibrary.sol";
import { StateLibrary } from "v4-core/libraries/StateLibrary.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { Ownable2Step } from "@openzeppelin/contracts/access/Ownable2Step.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title DynamicVolatilityFeeHook
/// @notice A Uniswap v4 hook that prices swaps dynamically from a per-pool EWMA of
///         realized price volatility. Calm markets trade near the base fee; volatile
///         markets pay progressively more, up to a configurable cap.
/// @dev The hook must be attached to a pool initialized with `LPFeeLibrary.DYNAMIC_FEE_FLAG`.
///      It stores one volatility state per `PoolId`, so a single deployment can serve many pools.
///
///      Volatility model:
///        - `afterSwap` observes the post-swap sqrt price and computes the absolute
///          relative price change `|p - p_last| / p_last` (WAD-scaled).
///        - The observation is blended into an EWMA:
///              ewma = decay(ewma, elapsed) * (1 - alpha) + observation * alpha
///        - `beforeSwap` converts the (time-decayed) EWMA into an LP fee:
///              fee = clamp(baseFee + volatilityMultiplier * ewma, minFee, maxFee)
///
///      The result is returned to the PoolManager with `LPFeeLibrary.OVERRIDE_FEE_FLAG`.
contract DynamicVolatilityFeeHook is Ownable2Step {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using LPFeeLibrary for uint24;
    using BeforeSwapDeltaLibrary for BeforeSwapDelta;

    // ---------------------------------------------------------------------
    // Constants
    // ---------------------------------------------------------------------

    /// @dev Fixed-point scale used for the EWMA and observation values.
    uint256 private constant WAD = 1e18;

    /// @dev Absolute upper bound for configured fees: 100% (1_000_000 hundredths of a bip).
    uint24 public constant MAX_FEE_CEILING = 1_000_000;

    /// @dev Upper bound on the volatility multiplier. Keeps `mulDiv` results far from
    ///      uint256 overflow even for pathological price observations.
    uint256 public constant MAX_VOLATILITY_MULTIPLIER = 1e36;

    /// @notice Hook permissions encoded in the deployed address (low 14 bits).
    ///         afterInitialize (1 << 12) | beforeSwap (1 << 7) | afterSwap (1 << 6).
    uint160 public constant REQUIRED_FLAGS = 0x10C0;

    // ---------------------------------------------------------------------
    // Structs
    // ---------------------------------------------------------------------

    /// @notice Per-pool volatility tracker.
    /// @param lastSqrtPriceX96 Last observed sqrt price (Q64.96).
    /// @param lastTimestamp Timestamp of the last observation.
    /// @param ewmaAbsReturn Exponentially weighted average absolute relative return (WAD).
    /// @param initialized Whether the pool has been initialized through this hook.
    struct VolatilityState {
        uint160 lastSqrtPriceX96;
        uint64 lastTimestamp;
        uint128 ewmaAbsReturn;
        bool initialized;
    }

    // ---------------------------------------------------------------------
    // Immutables & storage
    // ---------------------------------------------------------------------

    /// @notice The v4 PoolManager that is allowed to call the hook callbacks.
    IPoolManager public immutable poolManager;

    /// @notice Fee charged when volatility is zero, in hundredths of a bip.
    uint24 public baseFee = 500; // 0.05%

    /// @notice Lower bound applied to the computed fee, in hundredths of a bip.
    uint24 public minFee = 100; // 0.01%

    /// @notice Upper bound applied to the computed fee, in hundredths of a bip.
    uint24 public maxFee = 10_000; // 1.00%

    /// @notice WAD-scaled sensitivity of the fee to the EWMA volatility.
    /// @dev With a 0.1% (1e15) EWMA and a multiplier of 1e6, the fee premium is
    ///      1e15 * 1e6 / 1e18 = 1_000 (0.1%).
    uint256 public volatilityMultiplier = 1_000_000;

    /// @notice EWMA smoothing factor in WAD. Higher = more weight on the latest observation.
    uint256 public alpha = 0.2e18;

    /// @notice Window over which a stale volatility estimate decays linearly to zero.
    uint64 public decayWindow = 1 hours;

    /// @dev PoolId => volatility state.
    mapping(PoolId => VolatilityState) internal _states;

    // ---------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------

    event PoolInitialized(PoolId indexed poolId, uint160 sqrtPriceX96);
    event VolatilityUpdated(PoolId indexed poolId, uint256 observation, uint256 ewmaAbsReturn);
    event FeeUpdated(PoolId indexed poolId, uint24 fee);
    event FeeBoundsUpdated(uint24 baseFee, uint24 minFee, uint24 maxFee);
    event VolatilityMultiplierUpdated(uint256 volatilityMultiplier);
    event AlphaUpdated(uint256 alpha);
    event DecayWindowUpdated(uint64 decayWindow);

    // ---------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------

    error NotPoolManager();
    error ZeroAddress();
    error FeeTooLarge(uint24 fee);
    error InvalidFeeBounds();
    error InvalidAlpha();
    error MultiplierTooLarge(uint256 multiplier);
    error NotDynamicFeePool();

    // ---------------------------------------------------------------------
    // Modifiers
    // ---------------------------------------------------------------------

    modifier onlyPoolManager() {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        _;
    }

    // ---------------------------------------------------------------------
    // Construction
    // ---------------------------------------------------------------------

    /// @param _poolManager The Uniswap v4 PoolManager.
    /// @param initialOwner Owner allowed to tune the fee model.
    /// @dev Reverts unless the contract is deployed to an address whose low bits match
    ///      `REQUIRED_FLAGS`, which is why the deployment must be CREATE2-mined.
    constructor(IPoolManager _poolManager, address initialOwner) Ownable(initialOwner) {
        if (address(_poolManager) == address(0)) revert ZeroAddress();
        poolManager = _poolManager;

        Hooks.Permissions memory permissions = Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: true,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
        Hooks.validateHookPermissions(IHooks(address(this)), permissions);
    }

    // ---------------------------------------------------------------------
    // v4 hook callbacks
    // ---------------------------------------------------------------------

    /// @notice Seeds the volatility tracker with the pool's starting price.
    /// @dev Reverts if the pool was not initialized with `DYNAMIC_FEE_FLAG`, because the hook
    ///      can only return a fee override on dynamic-fee pools.
    function afterInitialize(address, PoolKey calldata key, uint160 sqrtPriceX96, int24)
        external
        onlyPoolManager
        returns (bytes4)
    {
        if (!key.fee.isDynamicFee()) revert NotDynamicFeePool();

        PoolId id = key.toId();
        // A uint64 timestamp is safe for any realistic chain age.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint64 timestamp = uint64(block.timestamp);
        _states[id] = VolatilityState({
            lastSqrtPriceX96: sqrtPriceX96, lastTimestamp: timestamp, ewmaAbsReturn: 0, initialized: true
        });
        emit PoolInitialized(id, sqrtPriceX96);
        return IHooks.afterInitialize.selector;
    }

    /// @notice Returns a volatility-adjusted fee override for the incoming swap.
    function beforeSwap(address, PoolKey calldata key, IPoolManager.SwapParams calldata, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId id = key.toId();
        uint24 fee = _feeFor(id);
        emit FeeUpdated(id, fee);

        return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, LPFeeLibrary.OVERRIDE_FEE_FLAG | fee);
    }

    /// @notice Observes the post-swap price and updates the pool's EWMA volatility.
    function afterSwap(address, PoolKey calldata key, IPoolManager.SwapParams calldata, BalanceDelta, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, int128)
    {
        _updateVolatility(key.toId());
        return (IHooks.afterSwap.selector, 0);
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    /// @notice Current fee that would be applied to the next swap in the pool.
    function feeFor(PoolId id) external view returns (uint24) {
        return _feeFor(id);
    }

    /// @notice Convenience overload accepting the full pool key.
    function feeFor(PoolKey calldata key) external view returns (uint24) {
        return _feeFor(key.toId());
    }

    /// @notice Time-decayed volatility estimate for a pool (WAD-scaled).
    function volatilityOf(PoolId id) external view returns (uint256) {
        VolatilityState storage s = _states[id];
        return _decay(s.ewmaAbsReturn, block.timestamp - uint256(s.lastTimestamp));
    }

    /// @notice Full volatility state for a pool.
    function stateOf(PoolId id) external view returns (VolatilityState memory) {
        return _states[id];
    }

    /// @notice Crops an arbitrary value into [minFee, maxFee]. Useful for off-chain simulation.
    function clampFee(uint256 fee) external view returns (uint24) {
        return _clamp(fee);
    }

    // ---------------------------------------------------------------------
    // Admin
    // ---------------------------------------------------------------------

    function setFeeBounds(uint24 newBaseFee, uint24 newMinFee, uint24 newMaxFee) external onlyOwner {
        if (newMaxFee > MAX_FEE_CEILING) revert FeeTooLarge(newMaxFee);
        if (newMinFee > newBaseFee || newBaseFee > newMaxFee) revert InvalidFeeBounds();
        baseFee = newBaseFee;
        minFee = newMinFee;
        maxFee = newMaxFee;
        emit FeeBoundsUpdated(newBaseFee, newMinFee, newMaxFee);
    }

    function setVolatilityMultiplier(uint256 newMultiplier) external onlyOwner {
        if (newMultiplier > MAX_VOLATILITY_MULTIPLIER) revert MultiplierTooLarge(newMultiplier);
        volatilityMultiplier = newMultiplier;
        emit VolatilityMultiplierUpdated(newMultiplier);
    }

    function setAlpha(uint256 newAlpha) external onlyOwner {
        if (newAlpha > WAD) revert InvalidAlpha();
        alpha = newAlpha;
        emit AlphaUpdated(newAlpha);
    }

    function setDecayWindow(uint64 newWindow) external onlyOwner {
        decayWindow = newWindow;
        emit DecayWindowUpdated(newWindow);
    }

    // ---------------------------------------------------------------------
    // Internal
    // ---------------------------------------------------------------------

    function _feeFor(PoolId id) internal view returns (uint24) {
        VolatilityState storage s = _states[id];
        if (!s.initialized) return baseFee;

        uint256 decayed = _decay(s.ewmaAbsReturn, block.timestamp - uint256(s.lastTimestamp));
        uint256 premium = Math.mulDiv(decayed, volatilityMultiplier, WAD);
        return _clamp(uint256(baseFee) + premium);
    }

    function _updateVolatility(PoolId id) internal {
        VolatilityState storage s = _states[id];
        if (!s.initialized) return;

        (uint160 currentPrice,,,) = poolManager.getSlot0(id);
        uint256 elapsed = block.timestamp - uint256(s.lastTimestamp);
        uint256 decayed = _decay(s.ewmaAbsReturn, elapsed);
        uint256 observation = _absReturn(s.lastSqrtPriceX96, currentPrice);

        // Saturate the observation to the storage width before blending. A pool with a
        // pathological (near-zero or extreme) price must never make this hook revert.
        if (observation > type(uint128).max) observation = type(uint128).max;

        // Split the blend into two mulDiv calls so no intermediate product can overflow.
        uint256 nextEwma = Math.mulDiv(decayed, WAD - alpha, WAD) + Math.mulDiv(observation, alpha, WAD);
        if (nextEwma > type(uint128).max) nextEwma = type(uint128).max;

        // nextEwma is saturated to the storage width above, so this cast cannot truncate.
        // forge-lint: disable-next-line(unsafe-typecast)
        s.ewmaAbsReturn = uint128(nextEwma);
        s.lastSqrtPriceX96 = currentPrice;
        // A uint64 timestamp is safe for any realistic chain age.
        // forge-lint: disable-next-line(unsafe-typecast)
        s.lastTimestamp = uint64(block.timestamp);

        emit VolatilityUpdated(id, observation, nextEwma);
    }

    /// @dev Absolute relative price change, WAD-scaled.
    function _absReturn(uint160 lastPrice, uint160 currentPrice) internal pure returns (uint256) {
        if (lastPrice == 0) return 0;
        uint256 diff = currentPrice > lastPrice
            ? uint256(currentPrice) - uint256(lastPrice)
            : uint256(lastPrice) - uint256(currentPrice);
        return Math.mulDiv(diff, WAD, lastPrice);
    }

    /// @dev Linear decay of a volatility estimate toward zero over `decayWindow`.
    function _decay(uint256 value, uint256 elapsed) internal view returns (uint256) {
        if (value == 0 || elapsed == 0) return value;
        uint256 window = decayWindow;
        if (window == 0 || elapsed >= window) return 0;
        return value * (window - elapsed) / window;
    }

    function _clamp(uint256 fee) internal view returns (uint24) {
        if (fee < minFee) return minFee;
        if (fee > maxFee) return maxFee;
        // maxFee is bounded by MAX_FEE_CEILING (1_000_000), which fits in uint24.
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint24(fee);
    }
}
