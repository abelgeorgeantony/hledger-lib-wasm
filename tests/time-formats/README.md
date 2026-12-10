# Time-format tests

What is tested, how to run it, and the hledger 2.0 behaviour these tests verify.

| Test | Needs | Run |
|---|---|---|
| `native/` — the real bridge (`bridge/Main.hs`, compiled unchanged) over the real hledger-lib readers | GHC + hledger-lib's dependencies, `vendor/hledger/hledger-lib` | `tests/time-formats/native/run.sh` |
| `session.test.mjs` — `js/hledger.js` against a scripted engine (format validation, handle isolation, stale loads, refusal of journal edits for time files, outdated builds) | Node 20+ | `node --test tests/time-formats/session.test.mjs` |
| `wasm.test.mjs` — the real built module through the real `js/hledger.js` | `./build.sh` output and `@bjorn3/browser_wasi_shim` | `node --test tests/time-formats/wasm.test.mjs` |

`native/run.sh` needs no WASM toolchain. See its header for `HLEDGER_LIB` and `USE_COMPAT_STUBS`.

## Semantics of the time formats in hledger 2.0 (pinned by the tests)

- **Exact durations, displayed to 2 decimals.**
  In hledger 2.0, `Hledger.Data.Timeclock` and `Hledger.Read.TimedotReader` retain high-precision quantities instead of prematurely rounding each session/entry to `0.01h`. Three `20m` sessions sum accurately to `1.00h` while still displaying with 2 decimal places (`asprecision: 2`).
- **A session across midnight is split into one transaction per day.**
- **Unfinished sessions are closed at the engine's current local time.** A clock-in in the future counts as zero. `parseFile` reports that clock as `asOf` (with `utcOffsetMinutes`), and `engineInfo().clock` reports the zone it uses. `js/storage.js` passes `TZ` (and `HOME=/`) to WASI, and `HledgerSession` dynamically refreshes `TZ` via `setTimeZone` if the local offset changes.
- **Strict reader vs source-level inspector:** `parseFile` reports pairing errors (`orphan clock-out`, `overlapping sessions`, `clock-out earlier than clock-in`) as `{ ok: false, error }` without throwing WASM exceptions. For editors that want raw entries, clock times, line numbers, and non-fatal diagnostics kept visible, use `inspectTimeclock(text)` and `inspectTimedot(text)`.
- **Timedot amounts have no commodity** (`""`); timeclock amounts are in `h`. Letter quantities (`AAB`) become one quarter-hour-multiple posting per distinct letter, each tagged `t:<letter>`.
- Time handles are read-only projections: `balanceTransaction`, `updateTransaction`, `deleteTransaction`, and `deleteTransactions` refuse them in both the bridge and the JS wrapper.
