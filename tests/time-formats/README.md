# Time-format tests

What is tested, how to run it, and the hledger 1.52.1 behaviour these tests pin on purpose.

| Test | Needs | Run |
|---|---|---|
| `native/` — the real bridge (`bridge/Main.hs`, compiled unchanged) over the real hledger-lib readers | GHC + hledger-lib's dependencies, `vendor/hledger/hledger-lib` | `tests/time-formats/native/run.sh` |
| `session.test.mjs` — `js/hledger.js` against a scripted engine (format validation, handle isolation, stale loads, refusal of journal edits for time files, outdated builds) | Node 20+ | `node --test tests/time-formats/session.test.mjs` |
| `wasm.test.mjs` — the real built module through the real `js/hledger.js` | `./build.sh` output and `npm install @bjorn3/browser_wasi_shim@0.4.2` in this directory; skipped otherwise | `node --test tests/time-formats/wasm.test.mjs` |

`native/run.sh` needs no WASM toolchain. See its header for `HLEDGER_LIB` and `USE_COMPAT_STUBS`.

## Semantics of the time formats in hledger 1.52.1 (pinned by the tests)

These come from the pinned sources, not from Wedger. The tests fail if an engine upgrade changes them.

- **Every session and every timedot quantity is rounded to 0.01 hour (36 seconds).**
  `Hledger.Data.Timeclock` rounds each session's hours to 2 decimals; the timedot reader rounds
  quantities written with units (`s`, `m`, `h`, `d`, `w`, ...) to 2 decimals. So `1s` is 0 h, `30s` is 0.01 h,
  `5m` is 0.08 h, and three `20m` entries are 0.99 h, not 1 h. Dots and bare numbers are exact.
  Totals are the sum of the rounded amounts.
- **A session across midnight is split into one transaction per day.** The part before midnight ends at
  23:59:59, not 24:00:00 (it is described `22:21-23:59`). Because of the rounding above this is invisible
  except when a session's exact duration lies within one second of a rounding boundary (about 1 split session
  in 36).
- **Unfinished sessions are closed at the engine's current local time.** A clock-in in the future counts
  as zero. `parseFile` reports that clock as `asOf` (with `utcOffsetMinutes`), and `engineInfo().clock` reports the
  zone it uses. The WASM engine has no time-zone database; `js/storage.js` gives WASI a `TZ` for the page's
  UTC offset, and `wasm.test.mjs` checks that the engine really uses it.
- **hledger refuses what Wedger's own parser can skip.** A clock-out with no clock-in, two overlapping
  sessions on one account, and a clock-out earlier than its clock-in are errors; `parseFile` returns them as
  `{ ok: false, error }` (hledger raises them with `error` from pure code, which the bridge catches).
- **Timedot amounts have no commodity** (`""`); timeclock amounts are in `h`. Letter quantities
  (`AAB`) become one quarter-hour-multiple posting per distinct letter, each tagged `t:<letter>`.
- Time handles are read-only projections: `balanceTransaction`, `updateTransaction`, `deleteTransaction` and
  `deleteTransactions` refuse them, in the bridge and in the JS wrapper.
