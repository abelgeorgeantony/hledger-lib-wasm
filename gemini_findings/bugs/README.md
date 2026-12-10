# Bugs & Problems in `hledger-lib-wasm`

Audit of `hledger-lib-wasm` (bridge version 4, `hledger-lib` 2.0) after implementing the v4 feature expansions and resolving all follow-up audit findings. All bugs below have been resolved, verified against the freshly rebuilt WASM artifact (`wasm/hledger-wasm-final.wasm.gz`), and covered by automated regression tests (102/102 passing in `tests/`).

## Active Bugs Summary

None — all documented bugs (`BUG-01` through `BUG-32`) are resolved.

## Recently Resolved v4 Audit Bugs

| ID | Severity | Area | Resolution | Details |
|---|---|---|---|---|
| **BUG-27** | **Medium** | Bridge / TimeInspect | Aligned `splitAccountDesc` with hledger 2.0 `singlespacednoncommenttext1p` (2+ horizontal whitespace chars, fixing single-tab mismatch), added leading-dot duration support (`.5h`), and added `single-space-separator` warning diagnostic for single-space/single-tab quantity tails while keeping hours 100% faithful to `TimedotReader` | [01-haskell-bridge-runtime-and-csv.md](./01-haskell-bridge-runtime-and-csv.md#bug-27) |
| **BUG-28** | **Medium** | Bridge / Reports | `roi` now uses `snd (reportSpan filteredj rspec)` (`dayPartitionToDateSpans`) to return per-period ROI entries in `data.periods` (plus tabular format support) and strips spurious zero `""` commodities via `cleanMixedAmount` / `amountsRaw` | [02-reports-and-queries.md](./02-reports-and-queries.md#bug-28) |
| **BUG-29** | **Medium** | Bridge / Reports | `holdings` / `lots` now attributes realized gains per `(account, commodity)` directly from `isDisposePosting` (`amountCostBasis - amountCost`, matching `Hledger.Cli.Commands.Holdings`), with unambiguous manual-gain fallback | [02-reports-and-queries.md](./02-reports-and-queries.md#bug-29) |
| **BUG-30** | **Medium** | Bridge / Mutations | Added `buildFileOverrides` across all mutation re-parses so every non-root file in `jfiles` is carried forward in `_fileoverrides`, preserving chained multi-file edits even before persisting back to VFS | [03-mutations-and-splicing.md](./03-mutations-and-splicing.md#bug-30) |
| **BUG-02** | **Low** | Bridge / CSV | Registered CSV handles as `FormatCsv` in Haskell so `onlyForJournals` refuses mutations upfront and `getJournalJSON` reports an accurate read-only CSV `blockedReason` and `format: "csv"` | [01-haskell-bridge-runtime-and-csv.md](./01-haskell-bridge-runtime-and-csv.md#bug-02) |
| **BUG-21** | **Low** | Bridge / Mutations | `balanceTransaction` and `previewTransaction` now auto-close unclosed `apply account` blocks by inserting matching `end apply account` directives before appending (with `{ closeApplyAccount: false }` opt-out) | [03-mutations-and-splicing.md](./03-mutations-and-splicing.md#bug-21) |
| **BUG-31** | **Low** | JS / Loading | `loadWasiShim()` now throws an actionable npm-install / `{ wasiShim }` error in Node.js instead of leaking `ERR_UNSUPPORTED_ESM_URL_SCHEME` | [04-js-bridge-and-wasi.md](./04-js-bridge-and-wasi.md#bug-31) |
| **BUG-32** | **Low** | Build / Tests | Fixed hledger 2.0 assertion wording & UTF-8 decoding in `BridgeTests.hs`, added `cabal.project.native` + `bridge-native-tests.cabal`, updated `run.sh`, and wired a native GHC 9.10 job into `.github/workflows/ci.yml` | [05-build-tests-and-docs.md](./05-build-tests-and-docs.md#bug-32) |

## Previously Documented v3 Bugs Verified Resolved

All of the following v3 bugs were empirically re-tested against bridge v4 and confirmed resolved:
- **BUG-01** (CSV error bricking shared WASM instance) — resolved (`journalFinalise` + strict forcing inside `safeJsonIO` + strict `EngineState`).
- **BUG-03** (Uncaught Haskell exceptions in reports & mutations) — resolved (`safeJsonIO` wraps every export).
- **BUG-04** (`accounts` broken on `depth:N` and declared accounts) — resolved.
- **BUG-05** (`commodities` missing declared & leaking `P`-directive commodities under `cur:`) — resolved.
- **BUG-06** (`HOME=/` missing in WASI env breaking `include *.rules`) — resolved.
- **BUG-07** (`HledgerSession` async races in `dispose()` / `#adopt()` / `#freeCurrentHandle()`) — resolved.
- **BUG-08** (`atomicModifyIORef'` thunk leak in `journalTable`/`handleFormats`) — resolved (single strict `EngineState`).
- **BUG-09** (`budget` unstyled, empty on half-open spans, assertions enabled) — resolved.
- **BUG-10** (`printtext` double blank lines `\n\n\n`) — resolved.
- **BUG-11** (`prices` unsorted and unstyled) — resolved.
- **BUG-12** (`payees` and `tags` dropping declared items / leaking co-occurring tags) — resolved.
- **BUG-13** (CRLF stray `\r` and mixed line endings) — resolved.
- **BUG-14** (Single `deleteTransaction` missing batch safety invariants) — resolved.
- **BUG-15** (Flat `BridgeStorage` breaking subdirectories & leading `/`) — resolved (`VirtualFS`).
- **BUG-16** (`parseCsv` hardcoded `"__wedger_tmp_rules__.rules"` & ignored `forecast`) — resolved (`parseCsvText`).
- **BUG-17** (Hardcoded `window.location`, `:5001`, top-level CDN imports, unconditional gzip stream) — resolved.
- **BUG-18** (`tests/time-formats/native/` stuck on hledger 1.52.1) — resolved (updated for hledger 2.0 and wired into CI under BUG-32).
- **BUG-19** (`check`/`checkstrict` silently ignoring query) — resolved (selective check names + validation).
- **BUG-20** (`splitQueryWords` ignoring unclosed quotes) — resolved (`wordsEither`).
- **BUG-22** (`cleanSourceName` `./` prefix & inconsistent invalid-handle errors) — resolved.
- **BUG-23** (`posixTimeZone()` frozen at startup) — resolved (`setTimeZone` + lazy refresh + `posixTimeZoneRule`).
- **BUG-24** (`bridge/hledger-wasm.cabal` `,,` typo and stale `--export` list) — resolved.
- **BUG-25** (`build.sh` hardcoded `~/.ghc-wasm/env` under `set -u`) — resolved.
- **BUG-26** (Outdated `README.md`) — resolved.
