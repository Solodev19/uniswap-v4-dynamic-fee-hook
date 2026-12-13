# Dynamic Volatility Fee Hook — Uniswap v4

[![tests](https://github.com/Solodev19/uniswap-v4-dynamic-fee-hook/actions/workflows/test.yml/badge.svg)](https://github.com/Solodev19/uniswap-v4-dynamic-fee-hook/actions/workflows/test.yml)
[![Solidity](https://img.shields.io/badge/Solidity-0.8.26-363636?logo=solidity&logoColor=white)](https://soliditylang.org)
[![Foundry](https://img.shields.io/badge/Built%20with-Foundry-000000)](https://book.getfoundry.sh/)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](./LICENSE)

A Uniswap v4 hook that makes the LP fee **respond to realized volatility** on a per-pool basis.

- Calm markets trade close to a low base fee.
- Volatile markets automatically pay a higher fee, capped by the pool owner.
- Volatility is measured on-chain from observed price changes using an EWMA, then decays over time.

Built with Solidity `0.8.26`, Foundry and Uniswap `v4-core v4.0.0`.

---

## Why this design

Uniswap v4 lets a hook override the LP fee on every swap by returning a value with
`LPFeeLibrary.OVERRIDE_FEE_FLAG` set. That turns a fee from a static number into a small
on-chain policy engine.

Most static-fee pools are mispriced in at least one regime:

- during calm periods a high fee overcharges traders;
- right after a large move a low fee underprices the risk borne by LPs.

This hook keeps the fee low while price is stable and raises it when price moves, using
information the pool already produces. It is a lightweight, dependency-free alternative to
external volatility oracles.

> The same hook skeleton can be repurposed for a limit-order / rebate hook. That variant is
> listed under [Roadmap](#roadmap).

---

## How it works

### Hook permissions

v4 reads the low 14 bits of the hook address to decide which callbacks to invoke. This hook
implements three callbacks:

| Callback | Purpose | Flag |
| --- | --- | --- |
| `afterInitialize` | Seed the pool's last price and timestamp | `1 << 12` (`0x1000`) |
| `beforeSwap` | Return the volatility-adjusted LP fee override | `1 << 7` (`0x80`) |
| `afterSwap` | Observe the post-swap price and update the EWMA | `1 << 6` (`0x40`) |

The required address suffix is therefore:

```text
0x10C0  (4288 decimal)
```

The constructor calls `Hooks.validateHookPermissions`, so deploying to an address without
those bits reverts. Deployment must be CREATE2-mined; see [Deployment](#deployment).

### Volatility model

For each `PoolId` the hook stores:

```solidity
struct VolatilityState {
    uint160 lastSqrtPriceX96; // last observed sqrt price
    uint64  lastTimestamp;    // last observation time
    uint128 ewmaAbsReturn;    // EWMA of |return|, WAD-scaled
    bool    initialized;
}
```

On every swap:

1. **Observe** the post-swap price and compute the absolute relative change:

   ```text
   observation = |p_now - p_last| / p_last        (WAD = 1e18)
   ```

2. **Decay** the previous estimate linearly toward zero over `decayWindow`:

   ```text
   decayed = ewma * max(0, decayWindow - elapsed) / decayWindow
   ```

3. **Blend** the observation into the EWMA:

   ```text
   ewma = decayed * (1 - alpha) + observation * alpha
   ```

   The observation is saturated to `uint128` and the blend uses two `Math.mulDiv` calls, so a
   pathological price can never overflow the computation and revert a swap. The result is
   saturated again before storage.

4. On the next **`beforeSwap`**, convert the (decayed) EWMA into a fee:

   ```text
   fee = clamp(baseFee + volatilityMultiplier * ewma / 1e18, minFee, maxFee)
   ```

   and return it as `LPFeeLibrary.OVERRIDE_FEE_FLAG | fee`.

### Default parameters

| Parameter | Default | Meaning |
| --- | --- | --- |
| `baseFee` | `500` | 0.05% — fee at zero volatility |
| `minFee` | `100` | 0.01% — lower clamp |
| `maxFee` | `10_000` | 1.00% — upper clamp |
| `volatilityMultiplier` | `1_000_000` | 0.1% EWMA → +0.1% fee |
| `alpha` | `0.2e18` | 20% weight on the newest observation |
| `decayWindow` | `1 hours` | time for a stale estimate to decay to zero |

Fees are expressed in hundredths of a bip, the same unit as Uniswap v4 (`1_000_000 = 100%`).

Worked example: a swap moves price by 0.1% (`ewma = 1e15`). The fee premium is
`1e15 * 1e6 / 1e18 = 1_000`, so the next swap pays `500 + 1_000 = 1_500` (0.15%).

---

## Contract API

### Hook callbacks (PoolManager only)

```solidity
function afterInitialize(address, PoolKey calldata key, uint160 sqrtPriceX96, int24)
    external returns (bytes4);

function beforeSwap(address, PoolKey calldata key, IPoolManager.SwapParams calldata, bytes calldata)
    external returns (bytes4, BeforeSwapDelta, uint24);

function afterSwap(address, PoolKey calldata key, IPoolManager.SwapParams calldata, BalanceDelta, bytes calldata)
    external returns (bytes4, int128);
```

All three revert with `NotPoolManager()` unless `msg.sender == address(poolManager)`.

`afterInitialize` also reverts with `NotDynamicFeePool()` if the pool was not initialized with
`LPFeeLibrary.DYNAMIC_FEE_FLAG`, because v4 only applies a fee override on dynamic-fee pools.

### Views

```solidity
function feeFor(PoolId id) external view returns (uint24);
function feeFor(PoolKey calldata key) external view returns (uint24);
function volatilityOf(PoolId id) external view returns (uint256);           // decayed EWMA
function stateOf(PoolId id) external view returns (VolatilityState memory);  // raw state
function clampFee(uint256 fee) external view returns (uint24);
```

### Admin (`onlyOwner`)

```solidity
function setFeeBounds(uint24 baseFee, uint24 minFee, uint24 maxFee) external;
function setVolatilityMultiplier(uint256 multiplier) external;
function setAlpha(uint256 alpha) external;          // must be <= 1e18
function setDecayWindow(uint64 window) external;
```

`setFeeBounds` enforces `minFee <= baseFee <= maxFee <= MAX_FEE_CEILING` (`1_000_000`, i.e.
100%). `setVolatilityMultiplier` rejects values above `MAX_VOLATILITY_MULTIPLIER` (`1e36`)
with `MultiplierTooLarge` so the fee `mulDiv` can never overflow. Ownership uses
`Ownable2Step`: a transfer only completes after the new owner calls `acceptOwnership()`.

### Events

```solidity
event PoolInitialized(PoolId indexed poolId, uint160 sqrtPriceX96);
event VolatilityUpdated(PoolId indexed poolId, uint256 observation, uint256 ewmaAbsReturn);
event FeeUpdated(PoolId indexed poolId, uint24 fee);
```

---

## Build & test

```bash
export PATH="$HOME/.foundry/bin:$PATH"
forge install          # only if lib/ is empty
forge build
forge test
forge test -vvv        # traces
```

Result on the reference environment:

```text
Ran 24 tests for test/DynamicVolatilityFeeHook.t.sol
Ran 5 tests for test/HookHardening.t.sol
29 passed; 0 failed; 0 skipped
```

The suite covers:

- hook address flag correctness and constructor validation;
- `PoolManager`-only access on every callback;
- initial state seeding via `afterInitialize` and rejection of static-fee pools;
- fee rising after a volatile swap and staying under `maxFee`;
- the actual fee emitted during `beforeSwap` (parsed from logs);
- linear decay back to the base fee;
- fee clamping, disabled premium (`multiplier = 0`) and frozen EWMA (`alpha = 0`);
- independent volatility state for two pools sharing one hook;
- symmetric absolute-return measurement;
- admin setters, bounds validation, owner-only access and two-step ownership transfer;
- bounded volatility multiplier;
- extreme-price overflow resistance using a mock pool manager that reports `sqrtPriceX96 = 1`
  and `type(uint160).max`.

### Test infrastructure

Tests inherit Uniswap's `Deployers` helper to spin up a real `PoolManager`, swap router,
liquidity router and ERC-20 tokens. The hook is attached to a pool initialized with
`LPFeeLibrary.DYNAMIC_FEE_FLAG`.

`test/utils/HookMiner.sol` brute-forces a CREATE2 salt so the deployed address ends in
`0x10C0`. Tests deploy with `new DynamicVolatilityFeeHook{salt: salt}(...)` and assert the
mined address matches.

---

## Tool-verified audit

> **Not a professional audit.** The per-finding review and hardening history live in
> [`AUDIT.md`](./AUDIT.md); this section records the *tool* evidence for the working tree
> that review ended in (post-hardening: `Ownable2Step`, saturating EWMA math, bounded
> volatility multiplier, static-fee-pool rejection). The commands below reproduce the
> numbers one-for-one.

Toolchain: `forge 1.10.1` (commit `7c15a1d`), `solc 0.8.26`, `evm_version = cancun`.
Verified **2026-12-13**.

| Tool | Command | Result |
| --- | --- | --- |
| Format | `forge fmt --check` | clean |
| Build | `forge build` | clean |
| Tests | `forge test` | **29 passed, 0 failed** (24 in `DynamicVolatilityFeeHook.t.sol` + 5 in `HookHardening.t.sol`) |
| Coverage | `forge coverage` | `src/DynamicVolatilityFeeHook.sol`: **96.43% lines** (81/84) · 90.83% statements (99/109) · 72.22% branches (13/18) · **94.74% funcs** (18/19) |
| Lint | `forge lint` | **0 findings** |

What the coverage gaps are (machine-generated with `forge coverage --report gaps`):

- the `feeFor(PoolKey)` overload (L225–226) is the one uncovered function — tests exercise
  the `PoolId` overload; the key-based one is a thin alias;
- defensive branches that no test triggers: the constructor's `ZeroAddress` revert, the
  not-yet-`initialized` guards in `_feeFor` / `_updateVolatility` (only reachable if the pool
  never ran `afterInitialize`), and the `_absReturn` `lastPrice == 0` guard;
- the post-blend `nextEwma` saturation clamp — the extreme-price tests saturate the *input*
  `observation` but never drive the blended result past `type(uint128).max`, so that
  direction stays uncovered (both saturations are kept because either one alone could be
  wrong).

Every fix in [`AUDIT.md`](./AUDIT.md) has a named regression test in the suite above.

**Repository hygiene** (checked 2026-12-13): no private keys or secrets in the tracked tree —
`git ls-files` contains no `.env`, key, or broadcast artifact. Deploy keys and RPC URLs come
from a git-ignored `.env` (`.env.example` is committed with `PRIVATE_KEY=0x...` placeholders
only). Local and Base-Sepolia-testnet `broadcast/` runs, plus `out/` and `cache/`, are
git-ignored. **CI** (`.github/workflows/test.yml`) runs `forge fmt --check`, `forge build`
and `forge test -vvv` on every push to `main` and on every PR.

This section is a tool-based re-verification; the repo remains **not audited by a third
party** — treat it as a reference implementation (residual risks are listed under
[Design decisions & limitations](#design-decisions--limitations) and in
[`AUDIT.md`](./AUDIT.md)).

---

## Deployment

The deployment script mines the salt against Foundry's canonical CREATE2 factory
(`0x4e59b44847b379578588920cA78FbF26c0B4956C`) and verifies the resulting address.

```bash
export PATH="$HOME/.foundry/bin:$PATH"

POOL_MANAGER=0x... \
OWNER=0x... \
forge script script/Deploy.s.sol:Deploy \
  --rpc-url "$RPC_URL" \
  --broadcast
```

Required env:

| Variable | Required | Description |
| --- | --- | --- |
| `POOL_MANAGER` | yes | The chain's Uniswap v4 `PoolManager` |
| `OWNER` | no | Fee-model owner (defaults to broadcaster) |

After deployment, initialize a pool with the hook and a **dynamic fee**:

```solidity
PoolKey memory key = PoolKey({
    currency0: currency0,
    currency1: currency1,
    fee: LPFeeLibrary.DYNAMIC_FEE_FLAG, // 0x800000
    tickSpacing: 60,
    hooks: IHooks(deployedHook)
});
poolManager.initialize(key, sqrtPriceX96);
```

The hook works with any number of pools simultaneously; state is keyed by `PoolId`.

A local dry run (no `--broadcast`) prints the deterministic hook address and its flag
suffix, e.g. `Flags: 4288` (`0x10C0`).

---

## Local end-to-end demo

One command spins up a throwaway Anvil chain, deploys a real `PoolManager`, a hook-enabled
dynamic-fee pool and liquidity, executes swaps, then verifies the fee response **on-chain**:

```bash
export PATH="$HOME/.foundry/bin:$PATH"
./script/demo.sh
```

Sample run:

```text
=== Dynamic volatility fee hook ===
hook flags (0x10C0 = 4288): 4288
fee unit = hundredths of a bip (1_000_000 = 100%)
base fee:                        500
fee before any swap (calm):      500
after 0.001 token0 sell, volatility (WAD): 199700399450748
fee after swap 1 (raised):       699
after 0.1 token0 sell, volatility (WAD): 200159760319560597
fee after swap 2 (higher):       10000

--- verified against the live Anvil chain (not the simulation) ---
fee now:          10000 (hundredths of a bip)
volatility now:   200159760319560597 (WAD)
advancing chain time by 3601s (past the 1h decay window) ...
fee after decay:  500 (back to base)
volatility after: 0
```

The driver starts and stops Anvil itself and uses Anvil's publicly known account #0 — no keys
or funds are needed. The narration lives in `script/LocalDemo.s.sol`; `script/demo.sh` runs it
and re-queries the deployed hook with `cast` to prove the values above come from the chain.

---

## Design decisions & limitations

- **Single global fee policy.** Fee parameters are shared by every pool that uses the hook.
  Per-pool configuration would be a natural extension.
- **Heuristic, not an oracle.** Volatility is inferred from the pool's own price. A single
  large swap can raise the next swap's fee; `alpha`, `maxFee` and `decayWindow` bound the
  effect, but this is not manipulation-proof.
- **Linear decay.** Chosen for gas efficiency and predictability. An exponential decay
  (e.g. per-second fixed-point factor) would be smoother at higher gas cost.
- **No fee accrual to a third party.** The fee is the standard LP fee; the hook does not take
  a cut. A rebate/limit-order variant could add `afterSwap` deltas and a claim ledger.
- **Owner trust.** Fee parameters are owner-controlled. Use a timelock or multisig for
  production; two-step ownership prevents a typo from permanently losing admin control.
- **Not audited.** Treat as a reference implementation. An internal review and hardening pass is
  documented in [`AUDIT.md`](./AUDIT.md); it is not a substitute for a professional audit.

## Roadmap

- Per-pool fee configuration and an owner-configurable `PoolId => config` mapping.
- Optional TWAP/median smoothing over multiple observations.
- A **limit-order + rebate** variant: `beforeSwap` returns a delta to fill resting orders and
  `afterSwap` accrues rebates to makers.
- Fork tests against a live `PoolManager` deployment.

---

## File layout

```text
uniswap-v4-dynamic-fee-hook/
├── foundry.toml
├── remappings.txt
├── src/
│   └── DynamicVolatilityFeeHook.sol
├── test/
│   ├── DynamicVolatilityFeeHook.t.sol
│   ├── HookHardening.t.sol
│   └── utils/HookMiner.sol
└── script/
    ├── Deploy.s.sol
    ├── LocalDemo.s.sol
    └── demo.sh
```
