# JavaScript Bridge & WASI Environment Bugs (`js/storage.js`, `js/hledger.js`)

---

## BUG-31

### [LOW] *(Resolved)* Unhelpful `ERR_UNSUPPORTED_ESM_URL_SCHEME` in Node.js when `@bjorn3/browser_wasi_shim` is not installed

- **Status:** Resolved. `loadWasiShim()` in `js/storage.js` now catches CDN import failure under Node.js and throws a clear error instructing the caller to run `npm install @bjorn3/browser_wasi_shim` or pass `{ wasiShim }`. Verified in `tests/runtime-and-worker.test.mjs`.

- **Location:** [js/storage.js](file:///home/abelgeorgeantony/workspace/side/hledger-lib-wasm/js/storage.js#L19-L43)

#### Root Cause
`loadWasiShim()` tries:
1. `import("@bjorn3/browser_wasi_shim")`
2. `createRequire(resolve(process.cwd(), "package.json")).resolve("@bjorn3/browser_wasi_shim")` (in Node.js)
3. Fallback: `import("https://cdn.jsdelivr.net/npm/@bjorn3/browser_wasi_shim@0.4.2/dist/index.js")` (for bare browsers).

When running in Node.js from a directory whose `node_modules` does not contain `@bjorn3/browser_wasi_shim` (for example, running `node` from the repo root where dependencies are only installed under `tests/node_modules/`), step 3 executes and Node's ESM loader throws:
```
Error [ERR_UNSUPPORTED_ESM_URL_SCHEME]: Only URLs with a scheme in: file, data, and node are supported by the default ESM loader. Received protocol 'https:'
```
This masks the actual problem (missing npm package) behind an opaque Node loader error.

#### Verified Reproduction
Running `node -e 'import("./js/hledger.js").then(m => m.HledgerSession.init())'` from the repository root (without root `npm install`) fails with `ERR_UNSUPPORTED_ESM_URL_SCHEME`.

#### Recommended Fix
In `loadWasiShim()`, when running under Node.js (`typeof process !== "undefined" && process.versions?.node`), throw a clear error explaining how to install `@bjorn3/browser_wasi_shim` or pass `{ wasiShim }` instead of falling through to the browser `https:` CDN import.
