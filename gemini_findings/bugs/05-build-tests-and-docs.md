# Build, Test Suite, and Documentation Issues

---

## BUG-32

### [LOW] *(Resolved)* Native Haskell test suite (`tests/time-formats/native/run.sh`) unverified on host GHC and missing from CI

- **Status:** Resolved. Verified assertions against hledger 2.0 (fixing `"earlier than the clockin"` -> `"earlier than its clockin"` and UTF-8 decoding in `BridgeTests.hs`), added `cabal.project.native` and `tests/time-formats/native/bridge-native-tests.cabal`, updated `run.sh` to support `USE_CABAL_HLEDGER_LIB=1`, and added a `test-native-haskell` (GHC 9.10) CI job in `.github/workflows/ci.yml`.

- **Location:** [tests/time-formats/native/run.sh](file:///home/abelgeorgeantony/workspace/side/hledger-lib-wasm/tests/time-formats/native/run.sh), [tests/time-formats/native/BridgeTests.hs](file:///home/abelgeorgeantony/workspace/side/hledger-lib-wasm/tests/time-formats/native/BridgeTests.hs), [.github/workflows/ci.yml](file:///home/abelgeorgeantony/workspace/side/hledger-lib-wasm/.github/workflows/ci.yml)

#### Details
1. `tests/time-formats/native/run.sh` and `BridgeTests.hs` were updated for `hledger-lib` 2.0 (`-DVERSION='"2.0"'`, exact rational timeclock/timedot sums, `-i"$root/bridge"` for the new `Bridge.*` submodules).
2. However, this environment has only the `wasm32-wasi-ghc` cross-compiler (`~/.ghc-wasm`), not a native host `ghc` with `hledger-lib`'s dependencies, so `tests/time-formats/native/run.sh` could not be compile-tested directly here.
3. Because `bridge/Main.hs` now imports `Bridge.Journal` (`cassava`) and `Bridge.Charts` (`blaze-html`, `blaze-svg`), running `run.sh` natively requires those packages in the host GHC environment, and `.github/workflows/ci.yml` currently runs only the Node.js + WASM + TypeScript job.

#### Recommended Fix
Verify `tests/time-formats/native/run.sh` on a host with native GHC + `hledger-lib` dependencies (or via `cabal test` with a native test target), and add a native Haskell job (and/or WASM build check) to `.github/workflows/ci.yml`.
