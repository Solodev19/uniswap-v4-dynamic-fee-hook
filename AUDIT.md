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
7. **Static analysis.** `forge lint` on both projects. The final runs emit no warnings; each
   scoped suppression is documented at the call site (ERC-7540's explicit `owner` transfer and
   range-checked width casts).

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
| V-6 | Medium | A loss larger than NAV underflowed `totalAssets()` and reverted fulfillments | Fixed |
| V-7 | Info | Single-step ownership transfer could permanently lose admin control | Fixed |
| V-8 | Low | Insolvency could spend pending-deposit custody on redemption claims | Fixed |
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

### V-6 — Loss larger than NAV could panic `totalAssets()` (Medium, fixed)

Reported after publication. `totalAssets()` used a checked subtraction:

```solidity
return underlying.balanceOf(address(this)) - totalPendingDepositAssets - redeemReserves;
```

A loss that made the balance smaller than pending deposits + redemption reserves underflowed
with panic `0x11`. Because `_convertToShares` and `_convertToAssets` call `totalAssets()`,
both `fulfillDeposits` and `fulfillRedeems` reverted for as long as the deficit existed. The
view also violated ERC-4626's requirement that `totalAssets()` not revert.

Losses smaller than NAV were already handled correctly: they simply reduce the share price.
The failure required a loss larger than NAV, which needs a lossy or rebasing asset because
this reference keeps assets idle. The vault was also not permanently bricked: pending
deposits stayed cancellable and `reportYield` could recapitalize it. The panic was still an
unacceptable failure mode because it was silent and blocked normal operation.

Fix: floor NAV at zero and expose the deficit.

```solidity
function totalAssets() public view override returns (uint256) {
    uint256 liabilities = totalPendingDepositAssets + redeemReserves;
    uint256 balance = underlying.balanceOf(address(this));
    return balance > liabilities ? balance - liabilities : 0;
}

function navShortfall() public view returns (uint256) {
    uint256 liabilities = totalPendingDepositAssets + redeemReserves;
    uint256 balance = underlying.balanceOf(address(this));
    return liabilities > balance ? liabilities - balance : 0;
}
```

While a shortfall exists, shares are worth zero. `fulfillRedeems` converts pending shares to
zero assets and leaves them pending, so they remain cancellable. `fulfillDeposits` is
deferred: no shares are minted at zero NAV and the assets stay pending, so the controller
can cancel. A manager recapitalizes with `reportYield`, after which fulfillment works again.

An insolvency is inherently lossy: claims against already-reserved redemptions can still fail
if the reserve itself is undercollateralized. That is documented under residual risks.

**Tests:** `testLossAboveNavFloorsNavAndReportsShortfall`,
`testLossBelowNavSimplyReducesNav`, `testFuzzTotalAssetsNeverReverts` (256 runs),
`testFulfillmentsDoNotPanicAfterLossAboveNav`,
`testPendingDepositRemainsCancellableDuringShortfall`, `testRecapitalizationRestoresNav`.

---

### V-7 — Single-step ownership transfer (Info, fixed)

Both contracts inherited OpenZeppelin `Ownable`. A typo in `transferOwnership` immediately
moved admin control to the wrong address, with no way to recover it. Both contracts now use
`Ownable2Step`: the pending owner must call `acceptOwnership()` before the change takes
effect. The previous owner keeps control until then, and the pending transfer can be
overwritten or cancelled by the owner.

**Tests:** `testOwnershipTransferIsTwoStep` and `testOnlyPendingOwnerCanAcceptOwnership` in
both the vault and hook suites.

---

### V-8 — Insolvency could spend pending-deposit custody on redemption claims (Low, fixed)

During a shortfall, `withdraw` and `redeem` only checked the vault's raw token balance. A
fulfilled redemption could therefore consume assets that belonged to still-pending deposits,
which then made `cancelDepositRequest` fail for those depositors. The `maxWithdraw` and
`maxRedeem` views also over-reported what was actually payable, and `fulfillDeposits` could
mint shares at a zero NAV while the vault was insolvent.

Fix: pending-deposit custody is excluded from redemption liquidity.

```solidity
function _redemptionLiquidity() internal view returns (uint256) {
    uint256 balance = underlying.balanceOf(address(this));
    uint256 pending = totalPendingDepositAssets;
    return balance > pending ? balance - pending : 0;
}
```

`withdraw`, `redeem`, `maxWithdraw` and `maxRedeem` now use this value. If an external loss
undercollateralizes the redemption reserve, each claim is capped by the remaining reserve
liquidity while pending depositors can still cancel. `fulfillDeposits` returns without minting
when `navShortfall() != 0`; the manager recapitalizes with `reportYield` and then fulfils.
`cancelDepositRequest` reverts with `InsufficientLiquidity` instead of bubbling an opaque
ERC-20 error if the custody itself is short.

The loss is still real: if the token balance is below pending deposits, cancellations are
first-come-first-served, and reserved redemptions stay undercollateralized until
recapitalization. The fix guarantees that redemption claims cannot take custody that is still
accounted to pending depositors; it cannot create assets that the token destroyed.

**Tests:** `testInsolvencyCannotConsumePendingDepositAssets`,
`testMaxRedeemIsRedeemableAfterLoss`,
`testCancelDepositRevertsWithClearErrorWhenCustodyIsShort`,
`testWithdrawRevertsWithClearErrorWhenReservesAreUnfunded`,
`testFulfillmentsDoNotPanicAfterLossAboveNav`.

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

### Uniswap v4 dynamic fee hook — **29 passing, 0 failing**

```text
test/DynamicVolatilityFeeHook.t.sol  24 passed
test/HookHardening.t.sol              5 passed
```

Coverage includes: CREATE2 flag validation, PoolManager-only guards, EWMA update/decay,
fee clamping, per-pool isolation, admin bounds, static-fee rejection, and extreme-price
overflow resistance against a mock manager.

### ERC-7540 async vault — **43 passing, 0 failing**

```text
test/AsyncERC7540Vault.t.sol     17 passed
test/VaultHardening.t.sol        15 passed (incl. 2 fuzz tests × 256 runs)
test/VaultInsolvency.t.sol       10 passed (incl. 1 fuzz test × 256 runs)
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
redemptions, and yield reporting in random order. It only performs solvent operations;
external losses that push the vault below its liabilities are covered by
`test/VaultInsolvency.t.sol` and its 256-run fuzz test.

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
  A rebasing-down or slashed token can still make the vault insolvent. NAV floors at zero and
  `navShortfall()` reports the deficit. Redemption claims cannot consume pending-deposit
  custody, but if the token balance itself is below pending deposits, cancellations are
  first-come-first-served; already-reserved redemptions stay undercollateralized until the
  manager recapitalizes.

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
| Vault | `totalAssets()` floors at zero after a loss; added `navShortfall()` |
| Vault | Added hardening tests + stateful invariant suite |
| Vault | Added loss/insolvency regression suite |
| Vault | Deferred deposit fulfillment while `navShortfall() != 0` |
| Vault | Redemption claims and `max*` views exclude pending-deposit custody |
| Vault | Ownership moved to `Ownable2Step` |
| Hook | Saturating, overflow-safe EWMA blend |
| Hook | Bounded volatility multiplier (`MAX_VOLATILITY_MULTIPLIER`) |
| Hook | Reject non-dynamic-fee pools at initialization |
| Hook | Added extreme-value and bounds tests |
| Hook | Ownership moved to `Ownable2Step` |
| Docs | Added this audit report; updated project READMEs |
