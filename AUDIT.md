# Security Review & Hardening Report

**Scope:** two Solidity projects in this repository

| Project | Contract | Commit reviewed |
| --- | --- | --- |
| Uniswap v4 dynamic fee hook | `uniswap-v4-dynamic-fee-hook/src/DynamicVolatilityFeeHook.sol` | post-hardening |
| ERC-7540 async vault | `erc7540-async-vault/src/AsyncERC7540Vault.sol` | post-hardening |

**Toolchain:** `forge 1.10.1`, `solc 0.8.26`, `evm_version = cancun`, Uniswap `v4-core v4.0.0`,
OpenZeppelin Contracts `v5.1.0`.

> This is an internal, best-effort review — **not** a substitute for a paid professional audit.
> It documents what was examined, what was changed, and which risks remain. See
> [Residual risks](#residual-risks--trust-assumptions).

---

## 1. Methodology

1. **Manual line-by-line review** of both contracts, their libraries, and the Uniswap v4
   `PoolManager` / `Pool` / `Hooks` / `LPFeeLibrary` code paths they depend on.
2. **Threat modelling** of each trust boundary: pool manager → hook, depositor → vault,
   operator → controller, manager → vault, asset token → vault.
3. **Targeted regression tests** for every issue found.
4. **Fuzzing** of the vault claim accounting and the hook fee clamp.
5. **Stateful invariant testing** of the vault (5 invariants, 100 runs × 50 calls = 5,000
   randomized calls per invariant run), tracking per-actor ledgers independently of the
   contract's global counters.
6. **Extreme-value testing** of the hook's fixed-point math using a mock pool manager that can
   report pathological sqrt prices.

All findings were fixed, and each fix is covered by a test. Full results are in
[§4 Test evidence](#4-test-evidence).

---

## 2. Findings

Severity uses a simple Low / Medium / High scale based on realistic impact for a deployed
instance. Status is **Fixed** unless stated otherwise.

| ID | Severity | Finding | Status |
| --- | --- | --- | --- |
| V-1 | Medium | A single dust deposit could revert an entire `fulfillDeposits` batch | Fixed |
| V-2 | Medium | Fee-on-transfer assets could inflate pending deposits / NAV | Fixed |
| V-3 | Low | Ceil/floor rounding could strand one side of a claim ledger | Fixed |
| V-4 | Low | Unfulfilled requests had no escape hatch (assets/shares could lock) | Fixed |
| V-5 | Info | Missing zero-address checks on claim receivers | Fixed |
| H-1 | Medium | Extreme price observation could overflow the EWMA blend and brick a pool | Fixed |
| H-2 | Low | Unbounded volatility multiplier could make `mulDiv` revert | Fixed |
| H-3 | Low | Hook would silently be ineffective on a static-fee pool | Fixed |
| H-4 | Info | Cap-less fee bounds / decay window are owner-controlled | Accepted |

---

## 3. Detail & fixes

### V-1 — Dust could brick a fulfillment batch (Medium, fixed)

**Before**

```solidity
uint256 shares = _convertToShares(assets, Math.Rounding.Floor);
if (shares == 0) revert ZeroShares();      // reverts the whole batch
```

`fulfillDeposits(address[])` loops over controllers. If any one pending deposit was too small
to mint a share (dust), the revert rolled back the *entire* batch. A griefer could create a
dust request and, if included in a batch, block every other depositor.

**After**

- A zero-share deposit is skipped (`continue`) and left pending.
- `fulfillRedeems` likewise skips zero-asset redemptions instead of reverting.
- `cancelDepositRequest` / `cancelRedeemRequest` let the owner/operator reclaim the dust, so
  skipping never traps funds.

**Tests:** `testFulfillDepositsSkipsDust`, `testFulfillWithNoPendingIsNoOp`.

---

### V-2 — Fee-on-transfer assets could inflate accounting (Medium, fixed)

**Before**

`requestDeposit` and `reportYield` credited the *requested* amount:

```solidity
underlying.safeTransferFrom(owner, address(this), assets);
pendingDepositAssets[controller] += assets;   // assumes received == assets
```

With a fee-on-transfer token the vault receives less than `assets`, but credits the full
amount. The shortfall becomes an unfunded liability (pending deposits or NAV), so the last
withdrawers cannot be paid.

**After**

Both functions measure the actual balance delta and credit only what arrived:

```solidity
uint256 balanceBefore = underlying.balanceOf(address(this));
underlying.safeTransferFrom(owner, address(this), assets);
uint256 received = underlying.balanceOf(address(this)) - balanceBefore;
if (received == 0) revert ZeroAmount();
pendingDepositAssets[controller] += received;
```

**Tests:** `testFeeOnTransferDepositCreditsReceivedAmount`,
`testFeeOnTransferYieldCreditsReceivedAmount`.

---

### V-3 — Rounding could strand a claim ledger (Low, fixed)

Deposit claims track both `claimableDepositAssets` and `claimableDepositShares`; redemptions
track `claimableRedeemAssets` and `claimableRedeemShares`. Partial claims round shares down
(assets path) or assets up (shares path). In an edge case, a `mint`/`withdraw` could consume
the *entire* asset side for slightly fewer than all shares (or vice-versa), leaving an orphan
ledger: shares with no backing, or reserved assets nobody could claim.

**After** — when a partial claim's rounding consumes the last unit of one side, the claim is
promoted to a full claim so both ledgers clear together:

```solidity
// _claimMint
if (assets == claimAssets) shares = claimShares;

// withdraw
if (shares == claimShares) assets = claimAssets;
```

This is value-neutral to the controller (the promoted amount is their own remaining claim) and
removes permanently stranded shares/reserves.

**Tests:** `testFuzzPartialDepositClaims` (256 runs), `testFuzzPartialRedeemClaims` (256 runs),
plus the `invariant_escrowedShares` / `invariant_reserveAccounting` invariants.

---

### V-4 — Unfulfilled requests could lock funds (Low, fixed)

If a request was never fulfilled (inactive manager, dust below share granularity), the assets
or shares had no way back out. Added controller/operator-only cancellation:

```solidity
function cancelDepositRequest(address controller) external nonReentrant returns (uint256 assets);
function cancelRedeemRequest(address controller) external nonReentrant returns (uint256 shares);
```

Both refund to the controller and emit `DepositRequestCancelled` / `RedeemRequestCancelled`.

**Tests:** `testCancelPendingDepositReturnsAssets`, `testCancelPendingRedeemReturnsShares`,
`testOperatorCanCancel`, `testUnauthorizedCancelReverts`, `testCancelWithNothingPendingReverts`.

---

### V-5 — Receiver zero-address checks (Info, fixed)

`withdraw` and `redeem` now revert with `ZeroAddress()` when `receiver == address(0)` instead
of relying on the asset token to reject it.

---

### H-1 — Extreme price observation could brick a pool (Medium, fixed)

**Before**

```solidity
uint256 nextEwma = (decayed * (WAD - alpha) + observation * alpha) / WAD;
```

`observation = |ΔsqrtPrice| / lastPrice` in WAD. If a pool starts at a very small sqrt price
and moves to a large one, `observation` can be astronomically large. `observation * alpha` then
overflows `uint256`, so `afterSwap` reverts. Because `afterSwap` runs inside every swap, the
pool becomes permanently unusable.

**After**

- The observation is saturated to `uint128` (the storage width) before use.
- The blend is split into two overflow-safe `Math.mulDiv` calls.
- The result is saturated again before being stored.

```solidity
if (observation > type(uint128).max) observation = type(uint128).max;
uint256 nextEwma = Math.mulDiv(decayed, WAD - alpha, WAD) + Math.mulDiv(observation, alpha, WAD);
if (nextEwma > type(uint128).max) nextEwma = type(uint128).max;
```

**Tests:** `testExtremePriceObservationDoesNotOverflow`,
`testRepeatedExtremeMovesDoNotOverflow` (drives the hook with a mock manager returning
`sqrtPriceX96 = 1` and `type(uint160).max`).

---

### H-2 — Unbounded volatility multiplier (Low, fixed)

`setVolatilityMultiplier` accepted any `uint256`. Combined with a large EWMA, the fee premium
`mulDiv(decayed, multiplier, WAD)` could overflow and revert, again bricking swaps. The setter
is now bounded by `MAX_VOLATILITY_MULTIPLIER = 1e36`, which keeps every `mulDiv` result far
below `uint256` max for any possible EWMA.

**Tests:** `testVolatilityMultiplierIsBounded`.

---

### H-3 — Static-fee pools (Low, fixed)

The hook only receives a fee override for pools initialized with `LPFeeLibrary.DYNAMIC_FEE_FLAG`
(see `Hooks.beforeSwap`). On a static-fee pool the override is silently ignored, so the hook
would appear to work while doing nothing. `afterInitialize` now rejects those pools:

```solidity
if (!key.fee.isDynamicFee()) revert NotDynamicFeePool();
```

**Tests:** `testStaticFeePoolRejected` (mock) and `testInitializeStaticFeePoolReverts`
(real `PoolManager`).

---

### H-4 — Owner-controlled parameters (Info, accepted)

The owner can set `baseFee`/`minFee`/`maxFee`, `volatilityMultiplier`, `alpha` and
`decayWindow`. Every fee is clamped to `maxFee <= 1_000_000` (100%) and the multiplier is
bounded, so the worst case is a valid-but-expensive pool, never a revert. Setting
`decayWindow = 0` effectively disables the volatility premium (fee stays at `baseFee`). This is
intended configuration surface, not a vulnerability; ownership should be a timelock or
multisig in production.

---

## 4. Test evidence

Run from each project directory after `export PATH="$HOME/.foundry/bin:$PATH"`.

### Uniswap v4 dynamic fee hook — **27 passing, 0 failing**

```text
test/DynamicVolatilityFeeHook.t.sol  22 passed
test/HookHardening.t.sol              5 passed
```

Coverage includes: CREATE2 flag validation, PoolManager-only guards, EWMA update/decay,
fee clamping, per-pool isolation, admin bounds, static-fee rejection, and extreme-price
overflow resistance against a mock manager.

### ERC-7540 async vault — **29 passing, 0 failing**

```text
test/AsyncERC7540Vault.t.sol     17 passed
test/VaultHardening.t.sol        11 passed (incl. 2 fuzz tests × 256 runs)
test/VaultInvariant.t.sol         1 invariant suite
```

The invariant suite runs **100 runs × 50 calls = 5,000 randomized calls** per run with **0
handler reverts** and checks:

| Invariant | Property |
| --- | --- |
| `invariant_solvent` | `asset.balanceOf(vault) >= totalPendingDepositAssets + redeemReserves`; `totalAssets()` never underflows |
| `invariant_pendingAccounting` | global pending counter equals the sum tracked per actor |
| `invariant_reserveAccounting` | global reserve counter equals the sum tracked per actor |
| `invariant_escrowedShares` | vault share balance equals escrowed redeems + unclaimed deposit shares |
| `invariant_supplyCoversEscrow` | `totalSupply >= balanceOf(vault)` |

The handler exercises deposits, cancels, fulfillments, partial claims by assets and shares,
redemptions, and yield reporting in random order.

### Reproduce

```bash
export PATH="$HOME/.foundry/bin:$PATH"

cd uniswap-v4-dynamic-fee-hook && forge clean && forge test
cd ../erc7540-async-vault        && forge clean && forge test
```

Both deploy scripts also simulate successfully with environment variables; see each project
README.

---

## 5. Residual risks & trust assumptions

These are **design properties**, not bugs, and are documented in the project READMEs:

**ERC-7540 vault**

- **Manager trust.** The manager decides *when* to fulfill and the exchange rate is taken from
  current NAV. A malicious or compromised manager can time fulfillments/yield to its advantage.
  Production deployments should put the manager behind a timelock, oracle or epoch mechanism.
- **Idle assets.** This reference holds assets in the vault; a real vault would need a strategy
  adapter plus a redemption liquidity buffer.
- **Aggregated `requestId == 0`.** Requests are discriminated by controller only. Per-request
  isolation would require request structs keyed by `requestId`.
- **No pause / emergency mode.** Add `Pausable` and a guarded recovery path if required.
- **Yield is manager-reported.** `reportYield` credits the actual tokens received; there is no
  oracle to verify that the reported yield is economically real.
- **Rebasing / blacklisting tokens.** Solvency relies on `balanceOf` behaving monotonically.
  Rebasing-down or blacklisting assets can break the accounting assumptions.

**Uniswap v4 hook**

- **Heuristic volatility.** Volatility is inferred from the pool's own price. A large swap can
  raise the next swap's fee. `alpha`, `maxFee` and `decayWindow` bound the effect, but this is
  not manipulation-proof and can be used to grief traders within the fee cap.
- **Linear decay.** Chosen for gas efficiency; an exponential decay would be smoother at higher
  gas cost.
- **Single global fee policy.** Fee parameters are shared by every pool using the hook.
- **Owner trust.** Fee parameters are owner-controlled; use a timelock/multisig.
- **No third-party fee accrual.** The fee is the standard LP fee; the hook takes no cut.

**Both**

- **Not audited.** These are educational/reference implementations. Do not deploy with real
  funds without an independent professional audit and, where applicable, a bug bounty.
- **No formal verification.** Invariants are tested empirically; they are not proven.

---

## 6. Change summary

| Area | Change |
| --- | --- |
| Vault | Batch fulfillment skips dust instead of reverting |
| Vault | `requestDeposit` / `reportYield` credit only received assets |
| Vault | Claim rounding promotes partial claims so ledgers clear together |
| Vault | Added `cancelDepositRequest` / `cancelRedeemRequest` + events |
| Vault | Added receiver zero-address checks; `nonReentrant` ordered first |
| Vault | Added hardening tests + stateful invariant suite |
| Hook | Saturating, overflow-safe EWMA blend |
| Hook | Bounded volatility multiplier (`MAX_VOLATILITY_MULTIPLIER`) |
| Hook | Reject non-dynamic-fee pools at initialization |
| Hook | Added extreme-value and bounds tests |
| Docs | Added this audit report; updated project READMEs |
