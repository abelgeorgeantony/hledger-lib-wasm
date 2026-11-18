# Bridge tests

```bash
cd tests && npm install
npm test                                              # tests ../wasm/hledger-wasm-final.wasm.gz
WASM=/path/to/new.wasm.gz GLUE=/path/to/glue.js npm test   # test a build before publishing it
```

* `statements.test.mjs`: Balance Sheet / Income Statement / Cash Flow figures, signs, accumulation,
  multi-commodity, empty periods, unclassified accounts. If a native `hledger` is on PATH
  (or `HLEDGER=...`), every expectation is also checked against the real CLI.
* `mutations.test.mjs`: single delete, atomic batch delete, included-file and forecast guards,
  failure atomicity, a 2000-transaction run.

Tests for a feature the loaded build doesn't advertise via `engineInfo()` are *skipped*, so a stale
binary shows up as skips plus the failing statement tests, never as a false pass.
