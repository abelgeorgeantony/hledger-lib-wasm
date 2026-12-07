// Node module-loader hooks for the session tests: js/hledger.js imports the generated WASM glue and
// the WASI shim from URLs. The tests answer those two imports with small stand-ins.
const STUBS = {
  "http://localhost:5001/wasm/hledger-wasm-final.js": "export default function ghc_wasm_jsffi() { return {}; }",
  "https://cdn.jsdelivr.net/npm/@bjorn3/browser_wasi_shim@0.4.2/dist/index.js": `
    export class File { constructor(data) { this.data = new Uint8Array(data); } }
    export class PreopenDirectory { constructor() {} }
    export class OpenFile { constructor() {} }
    export const ConsoleStdout = { lineBuffered: () => ({}) };
    export class WASI {
      constructor(args, env) { globalThis.__wasiEnv = env; this.wasiImport = {}; }
      initialize() {}
    }`,
};

export async function resolve(specifier, context, next) {
  if (STUBS[specifier]) return { url: specifier, shortCircuit: true };
  return next(specifier, context);
}

export async function load(url, context, next) {
  if (STUBS[url]) return { format: "module", source: STUBS[url], shortCircuit: true };
  return next(url, context);
}
