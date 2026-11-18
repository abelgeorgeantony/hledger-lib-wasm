# hledger-lib-wasm

Static browser/WASI experiment for using vanilla `hledger-lib` from JavaScript.

## Layout

- `vendor/hledger` is the unmodified upstream hledger checkout, pinned as a git submodule.
- `stubs/` contains local replacement packages for dependencies that do not make sense in browser WASI.
- `bridge/` contains the small Haskell executable that parses a journal and emits JSON.
- `js/` contains the browser-side WASI bridge.
- `js/vendor/browser-wasi-shim/` contains the local static WASI shim used by the bridge.
- `wasm/` is the expected place to copy the built `hledger-wasm.wasm` for browser serving.

## Setup

Install and activate the GHC WASM toolchain:

```bash
curl https://gitlab.haskell.org/haskell-wasm/ghc-wasm-meta/-/raw/master/bootstrap.sh | sh
source ~/.ghc-wasm/env
```

Build the Haskell bridge:

```bash
wasm32-wasi-cabal build hledger-wasm
```

Then copy the produced `hledger-wasm.wasm` into `wasm/` for browser use:

```bash
cp "$(find dist-newstyle -name 'hledger-wasm.wasm' -print -quit)" wasm/hledger-wasm.wasm
```

Open `index.html` in a browser. If your browser blocks loading `./wasm/hledger-wasm.wasm` from a local file URL, use the WASM file picker in the page to select `wasm/hledger-wasm.wasm` directly.

## Statement reports, mutations and engine capabilities (bridge version 2)

`balancesheet`, `incomestatement` and `cashflow` are configured like the hledger CLI's compound commands
(hledger 1.52.1: `Balancesheet.hs`, `Incomestatement.hs`, `Cashflow.hs`, `CompoundBalanceCommand.hs`):

| | accumulation | Liabilities / Revenues | Net |
|---|---|---|---|
| Balance Sheet | `Historical` (ending balances) | negated for display | Assets − Liabilities |
| Income Statement | `PerPeriod` | negated for display | Revenues − Expenses |
| Cash Flow | `PerPeriod` | n/a | Cash flows |

The library's `normalbalance_` only affects *sorting*; the sign flip is each subreport's `cbcsubreporttransform`.
Earlier builds used `id` there and the default `PerPeriod` mode everywhere, which gave a negative Liabilities/Revenues
section, a wrong Net, and a Balance Sheet that dropped balances before a begin date. Callers only pass a query string,
which cannot override any of this.

New in this version:

* `engineInfo()` → `{ bridgeVersion, hledgerLib, features }` (`session.engineInfo()` resolves `bridgeVersion: 1` on older builds).
* `runReport(h, "accounttypes", "")` → `[{ account, type }]`, `type: null` for accounts hledger could not classify.
* `deleteTransactions(h, "[ids]", forecast)`: atomic; all ids refer to the journal as loaded now; nothing changes unless
  every deletion succeeds and the result re-parses.
* `getJournalJSON` also returns `source`, `editable`, `blockedReason` per transaction.
* Edit/delete refuse transactions that come from an `include`d file (their line numbers belong to *that* file, but the
  splice targets the root text) and forecast transactions generated from periodic rules.

### Releasing
1. Rebuild the WASM (`./build.sh`) and commit `wasm/hledger-wasm-final.wasm.gz` **and** `wasm/hledger-wasm-final.js` together with `js/hledger.js`.
2. `cd tests && npm install && npm test`; every test must pass (none skipped for missing features).
3. jsDelivr caches branch URLs (`@main`) for a while: publish a tag/commit and point Wedger's `LIB_BASE` at it, or purge `https://purge.jsdelivr.net/gh/abelgeorgeantony/hledger-lib-wasm@main/...`.
