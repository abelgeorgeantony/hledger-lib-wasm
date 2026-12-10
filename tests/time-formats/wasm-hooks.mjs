// Loader hooks for wasm.test.mjs: js/hledger.js is loaded UNCHANGED, with its two URL imports answered
// by the real, locally built glue (wasm/hledger-wasm-final.js) and the real WASI shim from node_modules.
import { existsSync } from "node:fs";
import { pathToFileURL } from "node:url";
import { resolve as resolvePath } from "node:path";

const root = resolvePath(new URL("../..", import.meta.url).pathname);
const shimPath = [
  resolvePath(root, "tests/time-formats/node_modules/@bjorn3/browser_wasi_shim/dist/index.js"),
  resolvePath(root, "tests/node_modules/@bjorn3/browser_wasi_shim/dist/index.js"),
].find((p) => existsSync(p));
const MAP = {
  "@bjorn3/browser_wasi_shim": pathToFileURL(shimPath).href,
  "http://localhost:5001/wasm/hledger-wasm-final.js": pathToFileURL(resolvePath(root, "wasm/hledger-wasm-final.js")).href,
  "https://cdn.jsdelivr.net/npm/@bjorn3/browser_wasi_shim@0.4.2/dist/index.js": pathToFileURL(shimPath).href,
};

export async function resolve(specifier, context, next) {
  if (MAP[specifier]) return next(MAP[specifier], context);
  return next(specifier, context);
}
