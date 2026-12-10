// Node harness for the hledger-wasm bridge: mirrors js/hledger.js but loads the
// binary from disk, so any build can be tested before it is published.
//
//   WASM=/path/to/hledger-wasm-final.wasm.gz GLUE=/path/to/hledger-wasm-final.js npm test
//
// Defaults to the artifact in ../wasm/. Optionally, if a native `hledger` CLI is on
// PATH (or HLEDGER=/path/to/hledger), statement expectations are ALSO checked against
// the real CLI as an oracle.
import { WASI, File, PreopenDirectory, OpenFile, ConsoleStdout } from "@bjorn3/browser_wasi_shim";
import { readFileSync, writeFileSync, mkdtempSync } from "node:fs";
import { gunzipSync } from "node:zlib";
import { execFileSync } from "node:child_process";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
export const WASM_PATH = path.resolve(process.env.WASM ?? path.join(here, "../wasm/hledger-wasm-final.wasm.gz"));
const GLUE_PATH = path.resolve(process.env.GLUE ?? path.join(here, "../wasm/hledger-wasm-final.js"));

export async function loadEngine() {
  const { default: jsffi } = await import(pathToFileURL(GLUE_PATH).href);
  const virtualFiles = new Map();
  const fds = [
    new OpenFile(new File([])),
    ConsoleStdout.lineBuffered((m) => console.log("[wasm]", m)),
    ConsoleStdout.lineBuffered((m) => console.error("[wasm]", m)),
    new PreopenDirectory("/", virtualFiles),
  ];
  const wasi = new WASI([], ["HOME=/"], fds, { debug: false });
  const box = {};
  let bytes = readFileSync(WASM_PATH);
  if (WASM_PATH.endsWith(".gz")) bytes = gunzipSync(bytes);
  const { instance } = await WebAssembly.instantiate(bytes, { wasi_snapshot_preview1: wasi.wasiImport, ghc_wasm_jsffi: jsffi(box) });
  Object.assign(box, instance.exports);
  wasi.initialize(instance);
  const ex = instance.exports;
  let handle = null;
  const J = async (p) => JSON.parse(await p);
  return {
    has: (name) => typeof ex[name] === "function",
    setFile: (p, c) => virtualFiles.set(p, new File(new TextEncoder().encode(c))),
    clearFiles: () => virtualFiles.clear(),
    async info() { return ex.engineInfo ? J(ex.engineInfo()) : { ok: true, bridgeVersion: 1, features: [] }; },
    async load(text, forecast = false) { const r = await J(ex.parseJournal(text, forecast ? "1" : "")); if (r.ok) handle = r.handle; return r; },
    async parseCsv(csv, rulesPath) { const r = await J(ex.parseCsv(csv, rulesPath)); if (r.ok) handle = r.handle; return r; },
    report: async (name, q = "") => J(ex.runReport(handle, name, q)),
    txns: async () => J(ex.getJournalJSON(handle)),
    del: async (i) => J(ex.deleteTransaction(handle, i, "")),
    delMany: async (ids, forecast = false) => J(ex.deleteTransactions(handle, JSON.stringify(ids), forecast ? "1" : "")),
    upd: async (i, t) => J(ex.updateTransaction(handle, i, t, "")),
    add: async (t) => J(ex.balanceTransaction(handle, t, "")),
  };
}

/* ------------------------------------------------------------- normalisers */
const qty = (a) => Number(a.aquantity.decimalMantissa) / 10 ** a.aquantity.decimalPlaces;
const r6 = (n) => Math.round(n * 1e6) / 1e6;
/** [Amount] -> { COMMODITY: number }  (empty list -> {} : "no data", never a zero) */
export function byCommodity(list) {
  const out = {};
  for (const a of list ?? []) out[a.acommodity] = r6((out[a.acommodity] ?? 0) + qty(a));
  return out;
}
/** hledger compound report JSON -> { sections: { Title: { rows: {account: {COMM: n}}, total } }, net } */
export function normalizeStatement(report) {
  const sections = {};
  for (const [title, sub] of report.cbrSubreports) {
    sections[title] = {
      rows: Object.fromEntries(sub.prRows.map((r) => [r.prrName, byCommodity(r.prrTotal)])),
      total: byCommodity(sub.prTotals.prrTotal),
    };
  }
  return { sections, net: byCommodity(report.cbrTotals.prrTotal) };
}

/* -------------------------------------------------------- optional CLI oracle */
const HLEDGER = process.env.HLEDGER ?? "hledger";
let cliOk = null;
export function cliAvailable() {
  if (cliOk === null) { try { execFileSync(HLEDGER, ["--version"], { stdio: "pipe" }); cliOk = true; } catch { cliOk = false; } }
  return cliOk;
}
/** Runs the real hledger CLI: cmd is "bs" | "is" | "cf"; returns the same normal form. */
export function cliStatement(cmd, journalText, query = "") {
  const dir = mkdtempSync(path.join(tmpdir(), "hl-"));
  const file = path.join(dir, "j.journal");
  writeFileSync(file, journalText);
  const out = execFileSync(HLEDGER, ["-f", file, cmd, "--flat", ...query.split(/\s+/).filter(Boolean), "-O", "json"], { encoding: "utf8" });
  return normalizeStatement(JSON.parse(out));
}
