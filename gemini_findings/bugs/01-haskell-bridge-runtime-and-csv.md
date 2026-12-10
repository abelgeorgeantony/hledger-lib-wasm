# Haskell Bridge Runtime, CSV, and TimeInspect Bugs (`bridge/`)

---

## BUG-02

### [LOW] *(Remaining part)* CSV handles register as `FormatJournal`, producing confusing messages if mutated

- **Location:** [bridge/Main.hs](file:///home/abelgeorgeantony/workspace/side/hledger-lib-wasm/bridge/Main.hs#L121-L154), [bridge/Bridge/Journal.hs](file:///home/abelgeorgeantony/workspace/side/hledger-lib-wasm/bridge/Bridge/Journal.hs#L117-L124)
- **Status:** Resolved. `parseCsvCore` now registers CSV handles as `FormatCsv` in Haskell (while preserving `"format": "journal"` on the load result for JS session compatibility). `formatRichTxn` reports `editable: false` with `blockedReason: "it was imported from a CSV/delimited file, which is read-only; export it as journal text to edit"`, `getJournalJSON` reports `format: "csv"`, and `onlyForJournals` refuses all mutation calls upfront with a clear read-only CSV error. Verified in `tests/journal-and-source.test.mjs`.

#### Remaining Behavior (Verified)
Because `parseCsvCore` registers CSV handles as `FormatJournal` (to preserve backward compatibility with `tests/time-formats/session.test.mjs`, which asserts `s.format === "journal"` after `s.parseCsv()`):
1. `getJournalJSON()` reports `blockedReason: "it comes from the included file \"input.csv\" - edit that file instead"`, even though `"input.csv"` is a CSV conversion rather than an included journal file.
2. Calling `balanceTransaction()` on a CSV handle passes `onlyForJournals`, appends journal text onto the raw CSV text (`"Date,Desc,Amount\n..."`), and fails with a confusing syntax error (`"input:1:2:\n1 | Date,Desc,Amount\n  |  ^\nunexpected 'a'"`) instead of refusing CSV handles upfront.

#### Recommended Fix
Track a read-only / `FormatCsv` flag (or check `sourceName == "input.csv"` / `FormatCsv` in `onlyForJournals` and `mutationBlocker`) while keeping `format: "journal"` in `parseCsv`'s JS contract if backward compatibility is required.

---

## BUG-27

### [MEDIUM] *(Resolved)* `inspectTimedot` separator alignment with hledger 2.0 `TimedotReader` and single-space quantity warnings

- **Location:** [bridge/Bridge/TimeInspect.hs](file:///home/abelgeorgeantony/workspace/side/hledger-lib-wasm/bridge/Bridge/TimeInspect.hs#L140-L157), [bridge/Bridge/TimeInspect.hs](file:///home/abelgeorgeantony/workspace/side/hledger-lib-wasm/bridge/Bridge/TimeInspect.hs#L370-L505)
- **Status:** Resolved. Empirical testing against hledger 2.0's `TimedotReader` (`modifiedaccountnamep False` / `singlespacednoncommenttext1p`) confirmed that hledger actually requires **2+ horizontal whitespace characters** between account name and quantity (the single-space example in `TimedotReader.hs:138` is an upstream Haddock typo; lines 98-99 specify `doublespace: space space+` and `Common.hs:1084` confirms a single tab is not a separator). Fixed `splitAccountDesc` to split only on 2+ horizontal whitespace chars (fixing a real single-tab discrepancy with `TimedotReader`), added leading-dot numeric duration support (`.5h`), and added a `single-space-separator` warning diagnostic whenever a single-spaced entry ends with an unambiguous timedot quantity token (dots or numeric duration). Verified in `tests/journal-and-source.test.mjs`.

#### Root Cause
`inspectTimedotImpl` uses `splitAccountDesc` (which splits only on 2+ spaces or a tab) to separate account names from timedot quantities. However, hledger's `TimedotReader` (`modifiedaccountnamep False`) accepts single-space separation for single-word account names like `biz.research .` (documented directly in `vendor/hledger/hledger-lib/Hledger/Read/TimedotReader.hs:138`).

#### Verified Reproduction
Calling `session.inspectTimedot("2026-11-02\nwork.a .\nwork.b  ....\n")` returns:
```json
{
  "account": "work.a .",
  "rawNotation": "",
  "hours": 0,
  "sourceLine": 2
}
```
instead of `{ "account": "work.a", "rawNotation": ".", "hours": 0.25 }`.

#### Recommended Fix
When `splitAccountDesc` yields an empty `qtyRaw`, check whether the final whitespace-delimited token of `acct` is a valid timedot quantity (dots, letter group, or numeric duration with unit) and split it off when appropriate, matching `Hledger.Read.TimedotReader.timedotentryp`.
