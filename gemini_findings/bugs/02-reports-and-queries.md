# Report & Query Bugs (`bridge/Bridge/Reports.hs`)

---

## BUG-28

### [MEDIUM] *(Resolved)* `roi` ignores `options.interval` and emits a spurious zero `""` commodity in cashflow arrays

- **Status:** Resolved. `runRoiReport` now uses `dayPartitionToDateSpans` on `snd (reportSpan filteredj rspec)` to compute per-period ROI entries in `data.periods` (plus tabular format output) alongside top-level full-period summary fields, and uses `cleanMixedAmount` / `amountsRaw` to eliminate spurious zero-valued `""` commodities. Verified in `tests/reports-v4.test.mjs`.

- **Location:** [bridge/Bridge/Reports.hs](file:///home/abelgeorgeantony/workspace/side/hledger-lib-wasm/bridge/Bridge/Reports.hs#L832-L905)

#### Root Cause
1. **Ignored `interval`:** Line 832 binds `let (fullSpan, _) = reportSpan filteredj rspec`, discarding the `Maybe DayPartition` returned as the second tuple element, and only runs `computePeriod fullSpan`. Supplying `interval: "monthly"` or `interval: "yearly"` still returns only a single object covering the full span rather than per-period ROI entries plus an overall summary.
2. **Spurious zero `""` commodity in `cashflow` / `cashflows`:** In `cost \`maMinus\` gain` (when `gain` is `nullmixedamt` or `cost` is summed with `nullmixedamt`), `maMinus`/`maPlus` retains a zero-valued `Amount` with `acommodity = ""` alongside the real currency amount (`$-1000`).

#### Verified Reproduction
Calling `session.roi("", { investment: "acct:assets:inv", interval: "monthly", value: { type: "end", currency: "$" }, today: "2026-03-15" })` returns a single object with `begin: "2026-01-01", end: "2026-03-14"` (no monthly breakdown), and `data.cashflow` is:
```json
[
  { "acommodity": "", "aquantity": { "floatingPoint": 0 } },
  { "acommodity": "$", "aquantity": { "floatingPoint": -1000 } }
]
```

#### Recommended Fix
- When `snd (reportSpan filteredj rspec)` yields multiple spans (`dayPartitionToList`), compute `computePeriod` for each sub-span and return `{ periods: [...], total: computePeriod fullSpan }` (or include `periods` alongside top-level summary fields for backward compatibility).
- Filter zero-valued empty-commodity amounts (e.g. `mixedAmountStripCosts` / `filter (not . amountIsZero) . amounts`) before serializing `cashflow` and `cashflows`.

---

## BUG-29

### [MEDIUM] *(Resolved)* `holdings` / `lots` duplicates realized gain across all commodities held in the same brokerage account

- **Status:** Resolved. `runHoldingsReport` now keys `realizedByKey` by `(acctKey, commodity)`, computing realized gains directly from `isDisposePosting` postings (`amountCostBasis - amountCost`, matching `Hledger.Cli.Commands.Holdings`), with a clean fallback for unambiguous non-lot manual gain postings. Verified in `tests/reports-v4.test.mjs`.

- **Location:** [bridge/Bridge/Reports.hs](file:///home/abelgeorgeantony/workspace/side/hledger-lib-wasm/bridge/Bridge/Reports.hs#L697-L707), [bridge/Bridge/Reports.hs](file:///home/abelgeorgeantony/workspace/side/hledger-lib-wasm/bridge/Bridge/Reports.hs#L755)

#### Root Cause
`realizedByAcct` aggregates realized gain postings into a `Map AccountName MixedAmount` keyed only by `lotBaseAccount (paccount invP)` (without the disposed commodity symbol), and `buildRow` looks up `Map.findWithDefault nullmixedamt (lotBaseAccount acct) realizedByAcct` for *every* `(acct, comm)` row sharing that base account.

#### Verified Reproduction
Journal holding both `10 AAPL @ $100` and `5 MSFT @ $200` in `assets:brokerage`, then selling `5 AAPL @ $150` (realizing `$250` gain on `AAPL` only, `$0` on `MSFT`):
Calling `session.holdings("", { today: "2026-03-15", valueCurrency: "$" })` returns:
```json
[
  { "comm": "AAPL", "rgain": [250] },
  { "comm": "MSFT", "rgain": [250] }
]
```
`MSFT` erroneously reports AAPL's `$250` realized gain.

#### Recommended Fix
Key `realizedByAcct` by `(lotBaseAccount (paccount dispP), disposedCommodity)` by matching the disposal posting (`isDisposePosting` from `Hledger.Data.Lots`) in each transaction that contains a gain posting (`isGainPosting`), rather than taking the first non-gain posting and keying by account alone.
