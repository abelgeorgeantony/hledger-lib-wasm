# Transaction Mutation & Source Splicing Bugs (`bridge/Bridge/Mutations.hs`)

---

## BUG-21

### [LOW] *(Remaining part)* `balanceTransaction` appends inside an unclosed `apply account` block

- **Location:** [bridge/Bridge/Mutations.hs](file:///home/abelgeorgeantony/workspace/side/hledger-lib-wasm/bridge/Bridge/Mutations.hs#L157-L163)
- **Status:** Resolved. `balanceTransaction` and `previewTransaction` now close any unclosed `apply account` directives (`jparseparentaccounts`) by inserting matching `end apply account` lines before appending by default (`closeApplyAccount: true`, with a warning), and support `{ closeApplyAccount: false }` opt-out when inheriting the open scope is desired. Verified in `tests/journal-and-source.test.mjs`.

#### Remaining Behavior (Verified)
Appending `expenses:rent $10 / cash` to a root journal ending inside an unclosed `apply account expenses` block still produces `expenses:rent` -> `expenses:expenses:rent` unless the caller closes the directive (`end apply account`) or strips the prefix.

#### Recommended Fix
Either document this as intentional hledger directive scoping (now surfaced via `warnings`), or offer an option to auto-insert `end apply account` before appending.

---

## BUG-30

### [MEDIUM] *(Resolved)* Chained `updateTransactionInFile` / `deleteTransactionsInFile` edits across two different included files revert the first file if VFS is not updated between calls

- **Status:** Resolved. Added `buildFileOverrides` in `bridge/Bridge/Mutations.hs` carrying all non-root files from `jfiles journal` (with optional target replacement) into `_fileoverrides` on every mutation re-parse (`balanceTransaction`, `previewTransaction`, `updateTransaction`, `updateTransactionInFile`, `deleteTransaction`, `deleteTransactions`, `deleteTransactionsInFile`). Verified in `tests/journal-and-source.test.mjs`.

- **Location:** [bridge/Bridge/Mutations.hs](file:///home/abelgeorgeantony/workspace/side/hledger-lib-wasm/bridge/Bridge/Mutations.hs#L252-L260), [bridge/Bridge/Mutations.hs](file:///home/abelgeorgeantony/workspace/side/hledger-lib-wasm/bridge/Bridge/Mutations.hs#L350-L357)

#### Root Cause
When editing an included file `incA.journal`, `updateTransactionInFileImpl` builds:
```haskell
overrides = Map.fromList [(canonPath, newFileText), (origPath, newFileText)]
```
and reparses with `_fileoverrides = overrides`. This updates `jfiles` inside the handle's `Journal`, without modifying the WASI VFS. If the caller then edits a *second* included file `incB.journal` without first writing `incA.journal`'s returned `rawText` back to `session.fs`, `_fileoverrides` contains *only* `incB.journal`. During re-parse, hledger reads `incA.journal` from the stale VFS and silently reverts the earlier edit to `incA.journal`!

#### Verified Reproduction
1. Set `incA.journal` (`$10`) and `incB.journal` (`$20`) in `session.fs`, load `"include incA.journal\ninclude incB.journal\n"`.
2. `await session.updateTransactionInFile(0, "... $100 ...")` -> balance is `$120` (correct).
3. `await session.updateTransactionInFile(1, "... $200 ...")` -> balance becomes **`$210`** instead of **`$300`** (`incA.journal` silently reverted to `$10`).

#### Recommended Fix
Populate `_fileoverrides` with *all* non-root files currently in `jfiles journal` (with the newly edited target file replacing its prior text), so in-memory edits across multiple included files remain consistent even before the caller persists them to `session.fs` — or document clearly that callers must persist `{ file, rawText }` to `session.fs` immediately after each call.
