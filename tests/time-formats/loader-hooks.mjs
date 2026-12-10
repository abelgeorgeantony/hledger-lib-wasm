// Node module-loader hooks for the session tests: js/hledger.js imports the generated WASM glue and
// the WASI shim from URLs. The tests answer those two imports with small stand-ins.
const WASI_STUB = `
    export class File { constructor(data) { this.data = new Uint8Array(data); } }
    export class Directory { constructor(contents) { this.contents = contents; } }
    export class PreopenDirectory { constructor() {} }
    export class OpenFile { constructor() {} }
    export const ConsoleStdout = { lineBuffered: () => ({}) };
    export class WASI {
      constructor(args, env) { globalThis.__wasiEnv = env; this.wasiImport = {}; }
      initialize() {}
    }`;

const WASI_URL = "https://cdn.jsdelivr.net/npm/@bjorn3/browser_wasi_shim@0.4.2/dist/index.js";
const STUBS = {
  "http://localhost:5001/wasm/hledger-wasm-final.js": "export default function ghc_wasm_jsffi() { return {}; }",
  [WASI_URL]: WASI_STUB,
};

export async function resolve(specifier, context, next) {
  if (specifier === "@bjorn3/browser_wasi_shim") return { url: WASI_URL, shortCircuit: true };
  if (STUBS[specifier]) return { url: specifier, shortCircuit: true };
  return next(specifier, context);
}

export async function load(url, context, next) {
  if (STUBS[url]) return { format: "module", source: STUBS[url], shortCircuit: true };
  return next(url, context);
}
