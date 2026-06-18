# Swap-and-Add v4 — Build Plan & Progress Tracker

> **Living doc.** This is the source of truth for the build so work can resume even if
> chat context is lost. Spec lives in Notion (the "Prototype Build Brief"); this doc
> mirrors the agreed scope and tracks progress. The brief wins on any conflict.

## ▶ How to resume (read this first)
1. **Where things stand:** see the **"Current state (resume here)"** section lower down, and the
   phase checklist. Branch `swap-and-add-v4` (committed, local only). **Phases 0–5 done** — the agreed MVP
   scope (Add + native ETH) is complete.
2. **Sanity-check it still works:** `forge test --match-contract SwapAndAddLiquidityTest -vv` (expect 14 passing).
3. **Context:** builder is new to Solidity — work in small, testable steps and explain as you go.
   Read the Phase 5 design note (in the checklist) before writing code, and propose the breakdown first.
4. **Don't commit or push** unless asked.
>
> Minimal prompt to start a fresh session:
> *"Continue the Swap-and-Add v4 work — read docs/swap-and-add-plan.md first, then propose the Phase 5 breakdown."*

## Source docs (Notion)
- **Prototype Build Brief (THE spec):** https://app.notion.com/p/376c52b2548b81df88addc7b5fc43f5e
- **Design Doc (background only):** https://app.notion.com/p/239c52b2548b80a984aad711a4803f01

## What we're building
A standalone Uniswap v4 contract, `src/SwapAndAddLiquidity.sol`, that lets a user supply
**one** of a pool's two tokens (or both in any ratio) and, in a single transaction, receive
a standard PositionManager (POSM) ERC-721 NFT. The contract sources the missing token via an
exact-output swap. Deliberately a throwaway/MVP: optimize for **correct + simple**, not gas.

## Agreed scope (decided 2026-06-18)
**Add + Native ETH only.** Phases 0–5 below.
**Deferred / out of scope:** Rebalance (brief §3), custom off-chain routing / own-router (brief S1).

## Design: "mint-first" (brief §2)
Inside one `PoolManager.unlock` callback (our contract is the locker):
1. Pull user's input token **A** (Permit2 for ERC-20, `msg.value` for native).
2. Read live price (`StateLibrary.getSlot0`); compute exact `(a, b)` for liquidity `L`
   via `LiquidityAmounts.getAmountsForLiquidity`. `a` = input side, `b` = sourced side.
3. Flash-borrow B: `poolManager.take(B, this, b)` → tab `-b`.
4. Mint NFT to user: `posm.modifyLiquiditiesWithoutUnlock([MINT_POSITION(owner=USER), SETTLE_PAIR])`.
   POSM pulls `a`+`b` from our contract to pay the mint and gives the NFT to the user.
5. Repay: exact-output swap `A→B` for exactly `b` → `+b` cancels the take, `-a_swap` owed; enforce `a_swap ≤ amountInMax`.
6. Settle the `a_swap` of A → tab nets to 0.
7. Sweep leftover A back to the recipient.

### Three must-not-skip traps (brief §5)
1. Pass the user's **literal address** as the MINT `owner` (not the `MSG_SENDER` sentinel).
2. Use `modifyLiquiditiesWithoutUnlock`, **not** `modifyLiquidities` (latter re-enters `unlock` → reverts `AlreadyUnlocked`).
3. Our contract must grant a **Permit2 allowance to POSM**: `token.approve(permit2, max)` + `permit2.approve(token, posm, max, max)`. POSM settles via `permit2.transferFrom(ourContract, …)` where the Permit2 spender is POSM. Native side needs neither (settled via forwarded `msg.value`).

### Contract shape (proven by PositionManager.sol)
```
SwapAndAddLiquidity is SafeCallback, DeltaResolver, Permit2Forwarder
  constructor(IPoolManager pm, IAllowanceTransfer permit2, IPositionManager posm)
  add(AddParams p) payable returns (uint256 tokenId)   // pull input, unlock
  _unlockCallback(bytes)                                // the 7-step orchestration
  _pay(Currency,address,uint256)                        // settle our own debts
  receive() payable                                     // accept take()'d native ETH
```
Do NOT extend BaseActionsRouter (generic dispatch is overkill) or UniversalRouter (mint-only guard).

## Phases — each compiles and goes green before the next

- [x] **Phase 0 — Scaffold + harness.** Contract + no-op callback; pull input; `unlock` round-trips. Test inherits `PosmTestSetup`. ✅ `src/SwapAndAddLiquidity.sol` + `test/SwapAndAddLiquidity.t.sol`, 3 tests pass.
- [x] **Phases 1–3 — Mint-first Add (ERC-20).** ✅ Built as one coherent orchestration in `_unlockCallback` (splitting them in isolation would need throwaway entry points). take B (+1-wei buffer) → mint to user → settle surplus B → exact-out swap repay → settle input → sweep. Verified end-to-end by the 3 core-property tests (brief §10), both swap directions. Zero B-dust (surplus settled back, not swept).
- [x] **Phase 4 — Edge cases + safety.** ✅ one-sided above-range (no swap), one-sided below-range (full swap, a=0 path), `amountInMax` slippage revert. 7 tests total, all green.
- [x] **Phase 5 — Native ETH.** ✅ native pools (`currency0 == address(0)`), both directions. **Implemented:** the only contract change was in `_mintToUser` — when `key.currency0` is native and `amount0 > 0`, forward `amount0 + ROUNDING_BUFFER` as `msg.value` into `modifyLiquiditiesWithoutUnlock{value:}` and append `SWEEP(native, MSG_SENDER)` so POSM returns the unused native to this contract (MSG_SENDER → locker). Everything downstream (`_take`/`_settle`/`balanceOfSelf`/`transfer`/swap/input-sweep) was already native-aware via `CurrencyLibrary`/`DeltaResolver`, so both sub-cases (native-as-input, native-as-sourced) flow through the unchanged step 3–6 logic. Verified by 6 native tests (2 core-property directions, 2 one-sided, slippage, eth-mismatch), each asserting **`zap.balance == 0 && posm.balance == 0`** (no stuck ETH). 14 tests total, all green.
  - **Key verified facts:** `modifyLiquiditiesWithoutUnlock` is `payable` (POSM:182). POSM settles native via `settle{value:}` from its own balance (`DeltaResolver._settle`:42-43), not Permit2. `SWEEP` constant = `0x14`; decodes `abi.encode(Currency, address)` (`decodeCurrencyAndAddress`); `_sweep` sends POSM's whole native balance to `_mapRecipient(to)` (POSM:499-502). `MSG_SENDER (address(1))` maps to the locker = this contract (`BaseActionsRouter._mapRecipient`:61-69). `amountInMax` bounds only the swap leg's native spend (mint's native is POSM's delta, not ours).

## Test infra (already in repo)
New test inherits `test/shared/PosmTestSetup.sol` (deploys PoolManager + POSM + Permit2, seeds balances).
Local deployment, no fork. Commands:
```
forge build
forge test --match-contract SwapAndAddLiquidity -vvv
forge test --match-test <name> -vvvv
forge snapshot
```
Toolchain verified: forge 1.3.5, repo builds.

## Key reference points (file:line, verified)
- Single global lock; `unlock` reverts `AlreadyUnlocked` if already unlocked: v4-core `PoolManager.sol`, `Lock.sol`.
- `modifyLiquiditiesWithoutUnlock(bytes,bytes[])`: `src/interfaces/IPositionManager.sol:53`; impl `src/PositionManager.sol:182` (`isNotLocked`, no new unlock).
- POSM settle of mint pulls from locker via Permit2: `src/PositionManager.sol:456-461` (`_settlePair`) → `:528-535` (`_pay` else-branch `permit2.transferFrom`).
- Action constants: `src/libraries/Actions.sol` (MINT_POSITION=0x02, DECREASE=0x01, BURN=0x03, SETTLE_PAIR=0x0d, TAKE_PAIR=0x11).
- MINT_POSITION params encoding: `abi.encode(PoolKey, int24 tickLower, int24 tickUpper, uint256 liquidity, uint128 amount0Max, uint128 amount1Max, address owner, bytes hookData)` — `src/libraries/CalldataDecoder.sol:106`.
- SETTLE_PAIR params: `abi.encode(Currency c0, Currency c1)`; TAKE_PAIR: `abi.encode(Currency c0, Currency c1, address recipient)`.
- Sentinels: `ActionConstants.MSG_SENDER=address(1)`, `ADDRESS_THIS=address(2)`, `OPEN_DELTA=0`, `CONTRACT_BALANCE=0x80…`.
- Delta plumbing: `src/base/DeltaResolver.sol` (`_take`, `_settle`, `_getFullDebt`, `_getFullCredit`; `_settle` handles native).
- Swap call shape: `poolManager.swap(key, SwapParams{zeroForOne, amountSpecified (>0 = exact-out), sqrtPriceLimit}, hookData)`; limit = `zeroForOne ? MIN_SQRT_PRICE+1 : MAX_SQRT_PRICE-1` — see `src/V4Router.sol:188`.

## Progress log
- 2026-06-18: Plan agreed (Add + native ETH). Branch `swap-and-add-v4` created. Tasks #1–#6.
- 2026-06-18: Phase 0 done (scaffold + harness, 3 tests). Then Phases 1–4 done: full mint-first ERC-20 Add flow in `src/SwapAndAddLiquidity.sol`, verified by `test/SwapAndAddLiquidity.t.sol` — **7 tests, all green**. Production build clean. Only Phase 5 (native ETH) remains for the agreed MVP scope.
- 2026-06-18: Phase 5 (native ETH) done. 5a native-pool test infra → 5b `_mintToUser` forwards native + `SWEEP` → 5c/5d core properties both directions → 5e edge cases (one-sided ×2, slippage, eth-mismatch). **14 tests, all green**, build clean. The agreed MVP scope (Add + native ETH) is complete.

## Current state (resume here)
- **Contract:** `src/SwapAndAddLiquidity.sol` — `add(AddParams)` fully implements mint-first Add for **both ERC-20 and native ETH**, both swap directions. Native mint settle is handled in `_mintToUser` (forward `amount0 + ROUNDING_BUFFER` as `msg.value` + `SWEEP(native, MSG_SENDER)`).
- **Tests:** `test/SwapAndAddLiquidity.t.sol` — **14 passing**: ERC-20 core props ×2, native core props ×2 (sourced + input), ERC-20 one-sided ×2, native one-sided ×2, ERC-20 slippage, native slippage, deadline revert, ERC-20 unexpected-ETH revert, native eth-mismatch revert, native-pool setup sanity. Every native test asserts `zap.balance == 0 && posm.balance == 0`.
- **Run:** `forge test --match-contract SwapAndAddLiquidityTest -vv`
- **Next:** Agreed MVP scope (Add + native ETH) is **complete**. Deploy script: `script/DeploySwapAndAddLiquidity.s.sol` — `run(poolManager, permit2, positionManager)`, wires the zap to canonical pre-deployed deps (does not deploy them); dry-run verified. Verified per-chain dependency addresses (Sepolia incl.) + ready-to-run command in `docs/deployments.md`. Out-of-scope/deferred: Rebalance (brief §3), custom off-chain routing (brief S1).
- **Slither pass done (triaged):** `slither src/SwapAndAddLiquidity.sol --filter-paths "lib/"`. No real issues in our contract. Applied one CEI tidy — `_ensurePosmApproval` now sets the `_posmApproved` cache flag *before* the external approve calls (silenced the reentrancy-no-eth flag; was non-exploitable anyway because the global v4 lock blocks re-entry into `add`). Remaining 17 findings are all intentional (`getSlot0`/`swap` unused-return are v4 patterns; `block.timestamp` is a deadline guard) or pre-existing periphery code (`DeltaResolver` dead-code, `_v4` interface naming). `forge snapshot` not run (brief says optimize for correct + simple, not gas).
