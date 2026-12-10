# hledger-lib-wasm

WebAssembly/WASI bridge for unmodified upstream `hledger-lib` 2.0 (bridge v4), running in browsers (HTTP & HTTPS), Web Workers, Node.js, Deno, and Bun.

## Layout

- `vendor/hledger/` — unmodified upstream `hledger` 2.0 checkout (git submodule).
- `stubs/` — local replacement packages for terminal-only dependencies (`terminal-size`).
- `bridge/` — modular Haskell WASM reactor executable (`Main.hs` + `Bridge.{Types,Options,Reports,Journal,TimeInspect,Mutations,Charts}`).
- `js/` — environment-agnostic ESM runtime:
  - `js/hledger.js` — `HledgerSession`, `INPUT_FORMATS`, `FORMAT_FEATURES`, `formatSupport`, re-exports `VirtualFS`, `BridgeStorage`, `HledgerWorkerSession`.
  - `js/storage.js` — hierarchical `VirtualFS`, `BridgeStorage` singleton, WASI setup (`TZ`, `HOME=/`), `posixTimeZone`, `posixTimeZoneRule`.
  - `js/worker.js` & `js/worker-session.js` — dedicated Web Worker host and `HledgerWorkerSession` proxy (with `AbortSignal` & `terminate()`).
  - `js/hledger.d.ts` — full TypeScript declarations.
- `wasm/` — compiled & optimized WASM artifacts (`hledger-wasm-final.js`, `hledger-wasm-final.wasm.gz`, `hledger-wasm-final.wasm.br`).
- `tests/` — automated Node.js + WASM + native Haskell test suites.

## Quick Start

```js
import { HledgerSession, VirtualFS } from "hledger-lib-wasm";

const session = await HledgerSession.init({
  // All options are optional; defaults resolve relative to import.meta.url ("../wasm/").
  onProgress: ({ loaded, total }) => console.log(`WASM ${loaded}/${total}`),
});

// Hierarchical virtual filesystem for include / CSV rules
session.fs.setFile("2026/jan.journal", `
2026-01-05 Coffee
    expenses:food   $4.50
    assets:cash
`);

await session.loadJournal("include 2026/jan.journal\n");

// Run single-period or multi-period reports with full ReportOptions
const bal = await session.balance("acct:expenses", { accountListMode: "tree", depth: 2 });
const monthly = await session.multiBalance("acct:expenses", { interval: "monthly", rowTotal: true, average: true });
const chart = await session.chart("balance", "acct:expenses"); // { chart, svg, csv }

await session.dispose();
```

### Web Worker Mode

```js
import { HledgerWorkerSession } from "hledger-lib-wasm";

const session = await HledgerWorkerSession.init();
await session.fs.setFile("sub/inc.journal", "...");
await session.loadJournal("include sub/inc.journal\n");
const stats = await session.stats();
session.terminate();
```

## Bridge v4 Capabilities (`hledger-lib` 2.0)

- **Input formats & rich `InputOpts`:** `loadFile(text, format, options)` for `"journal"`, `"timeclock"`, and `"timedot"` with `forecast` (boolean or `{ from, to }`), `auto`, `strict`, `ignoreAssertions`, `inferCosts`, `inferEquity`, `aliases`, `pivot`, and `today`; plus `parseCsv(csvText, rulesText, options)` (CSV/TSV/SSV + custom separator) and `parseCsvPreview(csvText, separator)` (Cassava RFC-4180 tokenizer).
- **Structured `ReportOptions`:** `runReport(name, query, options)` and typed helpers (`balance`, `multiBalance`, `balancesheet`, `balancesheetequity`, `incomestatement`, `cashflow`, `budget`, `register`, `aregister`, `print`, `printText`, `prices`, `accounts`, `commodities`, `payees`, `tags`, `descriptions`, `codes`, `notes`, `files`, `accountTypes`, `stats`, `activity`, `holdings`, `lots`, `roi`, `close`, `check`, `checkStrict`, `chart`) supporting `period`, `interval`, `accountListMode`, `depth`, `foldDepth`, `drop`, `empty`, `average`, `rowTotal`, `percent`, `invert`, `sortAmount`, `real`, `date2`, `statuses`, `pivot`, `balanceCalc`, `balanceAccum`, `cost` (`-B`), `value` (`-V`/`-X`), `inferPrices`, `declarables`, selective `checks`, ad-hoc `asserts`, native SVG `chart`, and export formats (`json`, `txt`, `csv`, `tsv`, `html`, `ledger`, `svg`).
- **Rich Journal, Directives & Time Inspection:** `getJournalJSON()` includes `sourceSpan`, structured `amounts`, `status`, `date2`, `code`, `payee`, `note`, `comment`, `tags`, `realness`, `balanceAssertion`, `isGenerated`, and `isModified`; `getDirectives()` exposes declarations and `jitems`; `inspectTimeclock()` and `inspectTimedot()` return source-level entries, sessions, and non-fatal diagnostics.
- **Safe Mutations & Formatting:** EOL-preserving splicing, directive-injection guard, `previewTransaction()` dry-run, `formatTransaction()`, and included-file mutations (`updateTransactionInFile`, `deleteTransactionsInFile`) validated via hledger 2.0's `_fileoverrides`.
- **Runtime Safety & Observability:** `FinalizationRegistry` handle cleanup, warnings channel (`warnings: string[]` via `setWarningHandler`), dynamic `setTimeZone()`, `posixTimeZoneRule()`, per-session `VirtualFS` isolation, and `memoryStats()`.

## Building

Install the GHC WASM toolchain (`ghc-wasm-meta`), then run:

```bash
./build.sh
```

Set `GHC_WASM_ENV=/path/to/env` if your toolchain env script is not at `~/.ghc-wasm/env`, and `CLEAN_BUILD=1` for a clean rebuild.

## Testing

```bash
cd tests && npm install && npm test
```

Native Haskell bridge tests (no WASM toolchain required, needs native GHC + hledger-lib dependencies):

```bash
tests/time-formats/native/run.sh
```
