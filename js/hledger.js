// hledger-lib-wasm/js/hledger.js
// Environment-agnostic JS/WASM session bridge for hledger-lib 2.0 (bridge v4).

import {
  BridgeStorage,
  VirtualFS,
  createWasiEnvironment,
  loadWasiShim,
  posixTimeZone,
  posixTimeZoneRule,
} from "./storage.js";

export {
  BridgeStorage,
  VirtualFS,
  createWasiEnvironment,
  loadWasiShim,
  posixTimeZone,
  posixTimeZoneRule,
};

const DEFAULT_WASM_URL = new URL("../wasm/hledger-wasm-final.wasm.gz", import.meta.url).href;
const DEFAULT_GLUE_URL = new URL("../wasm/hledger-wasm-final.js", import.meta.url).href;

const WASM_MAGIC = [0x00, 0x61, 0x73, 0x6d];
const GZIP_MAGIC = [0x1f, 0x8b];

function hasMagic(bytes, magic) {
  if (!bytes || bytes.byteLength < magic.length) return false;
  for (let i = 0; i < magic.length; i++) {
    if (bytes[i] !== magic[i]) return false;
  }
  return true;
}

async function readResponseBytesWithProgress(response, url, onProgress) {
  const totalHeader = response?.headers?.get?.("content-length");
  const total = totalHeader ? Number(totalHeader) : null;
  const knownTotal = Number.isFinite(total) && total > 0 ? total : null;

  if (response?.body && typeof response.body.getReader === "function") {
    const reader = response.body.getReader();
    const chunks = [];
    let loaded = 0;
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      const chunk = value instanceof Uint8Array ? value : new Uint8Array(value);
      chunks.push(chunk);
      loaded += chunk.byteLength;
      if (typeof onProgress === "function") {
        onProgress({ loaded, total: knownTotal, url });
      }
    }
    const merged = new Uint8Array(loaded);
    let offset = 0;
    for (const c of chunks) {
      merged.set(c, offset);
      offset += c.byteLength;
    }
    return merged;
  }

  const ab = await response.arrayBuffer();
  const bytes = new Uint8Array(ab);
  if (typeof onProgress === "function") {
    onProgress({ loaded: bytes.byteLength, total: knownTotal ?? bytes.byteLength, url });
  }
  return bytes;
}

async function fetchOrReadBytes(url, onProgress) {
  let fetchErr = null;
  if (typeof globalThis.fetch === "function") {
    try {
      const resp = await globalThis.fetch(url);
      if (resp && resp.ok === false) {
        throw new Error(`Failed to fetch hledger WASM (HTTP ${resp.status} ${resp.statusText ?? ""})`.trim());
      }
      return await readResponseBytesWithProgress(resp, url, onProgress);
    } catch (err) {
      // Only fall back to node:fs for file: URLs (Node's built-in fetch doesn't support file:)
      if (!String(url).startsWith("file:")) throw err;
      fetchErr = err;
    }
  }

  if (String(url).startsWith("file:")) {
    try {
      const [{ readFile }, { fileURLToPath }] = await Promise.all([
        import("node:fs/promises"),
        import("node:url"),
      ]);
      const buf = await readFile(fileURLToPath(url));
      const bytes = new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength);
      if (typeof onProgress === "function") {
        onProgress({ loaded: bytes.byteLength, total: bytes.byteLength, url });
      }
      return bytes;
    } catch (fsErr) {
      throw fetchErr ?? fsErr;
    }
  }

  throw fetchErr ?? new Error(`Unable to load WASM from ${url}: fetch is unavailable`);
}

async function decodeWasmPayload(rawInput, sourceUrl = "") {
  const bytes =
    rawInput instanceof Uint8Array
      ? rawInput
      : rawInput instanceof ArrayBuffer
        ? new Uint8Array(rawInput)
        : ArrayBuffer.isView(rawInput)
          ? new Uint8Array(rawInput.buffer, rawInput.byteOffset, rawInput.byteLength)
          : (() => { throw new TypeError("wasmBytes must be an ArrayBuffer or TypedArray"); })();

  if (hasMagic(bytes, WASM_MAGIC)) {
    return bytes;
  }

  if (hasMagic(bytes, GZIP_MAGIC)) {
    if (typeof globalThis.DecompressionStream === "function") {
      const stream = new Response(bytes).body.pipeThrough(new DecompressionStream("gzip"));
      return new Uint8Array(await new Response(stream).arrayBuffer());
    }
    const { gunzipSync } = await import("node:zlib");
    const out = gunzipSync(bytes);
    return new Uint8Array(out.buffer, out.byteOffset, out.byteLength);
  }

  if (String(sourceUrl).endsWith(".br")) {
    const { brotliDecompressSync } = await import("node:zlib");
    const out = brotliDecompressSync(bytes);
    return new Uint8Array(out.buffer, out.byteOffset, out.byteLength);
  }

  // Fallback for mocked tests that pass custom bytes straight to a mocked WebAssembly.instantiate
  return bytes;
}

async function instantiateEngine(options = {}) {
  const glueUrl = options.glueUrl ?? DEFAULT_GLUE_URL;
  const wasmUrl = options.wasmUrl ?? DEFAULT_WASM_URL;
  const fs = options.fs ?? BridgeStorage;

  const [wasi, glueMod, rawBytes] = await Promise.all([
    createWasiEnvironment({
      fs,
      wasiShim: options.wasiShim,
      wasiEnv: options.wasiEnv,
      onStdout: options.onStdout,
      onStderr: options.onStderr,
      useDstRule: options.useDstRule,
      debug: options.debug,
    }),
    typeof options.glueFactory === "function"
      ? Promise.resolve({ default: options.glueFactory })
      : import(glueUrl),
    options.wasmBytes != null
      ? Promise.resolve(options.wasmBytes)
      : fetchOrReadBytes(wasmUrl, options.onProgress),
  ]);

  const ghc_wasm_jsffi = glueMod.default ?? glueMod;
  const wasmBytes = await decodeWasmPayload(rawBytes, options.wasmBytes != null ? "" : wasmUrl);

  const instance_exports = {};
  const { instance } = await WebAssembly.instantiate(wasmBytes, {
    wasi_snapshot_preview1: wasi.wasiImport,
    ghc_wasm_jsffi: ghc_wasm_jsffi(instance_exports),
  });

  Object.assign(instance_exports, instance.exports);
  wasi.initialize(instance);

  return {
    instance,
    fs,
    lastTz: options.useDstRule ? posixTimeZoneRule() : posixTimeZone(),
    useDstRule: Boolean(options.useDstRule),
  };
}

// Shared default WASM runtime when HledgerSession.init() is called without isolation/custom overrides.
let sharedRuntimePromise = null;

function needsIsolatedRuntime(options) {
  if (!options || typeof options !== "object") return false;
  return Boolean(
    options.isolated ||
    (options.fs && options.fs !== BridgeStorage) ||
    options.wasmUrl ||
    options.glueUrl ||
    options.wasmBytes ||
    options.glueFactory ||
    options.wasiEnv ||
    options.wasiShim ||
    options.onStdout ||
    options.onStderr ||
    options.useDstRule
  );
}

function getRuntime(options = {}) {
  if (needsIsolatedRuntime(options)) {
    const fs = options.fs ?? (options.isolated ? new VirtualFS() : BridgeStorage);
    return instantiateEngine({ ...options, fs });
  }
  if (!sharedRuntimePromise) {
    sharedRuntimePromise = instantiateEngine(options).catch((err) => {
      sharedRuntimePromise = null;
      throw err;
    });
  }
  return sharedRuntimePromise;
}

// Safety net: free leaked Haskell handles if an HledgerSession is garbage-collected without dispose().
const handleFinalizer =
  typeof FinalizationRegistry === "function"
    ? new FinalizationRegistry(({ instance, handle }) => {
        try {
          if (typeof instance?.exports?.freeJournal === "function") {
            void instance.exports.freeJournal(handle);
          }
        } catch {
          // Ignore errors during GC cleanup
        }
      })
    : null;

let tmpCsvSeq = 0;

/** The text formats the engine can read via loadFile(). The format is always named by the caller. */
export const INPUT_FORMATS = Object.freeze(["journal", "timeclock", "timedot"]);

/** engineInfo().features a build needs before it can read each format (journals work on every build). */
export const FORMAT_FEATURES = Object.freeze({
  journal: [],
  timeclock: ["parse-file", "timeclock-reader"],
  timedot: ["parse-file", "timedot-reader"],
});

/**
 * Whether an engineInfo() result can read `format`: { supported, missing: [feature names] }.
 * An unknown format is never supported.
 */
export function formatSupport(info, format) {
  if (!INPUT_FORMATS.includes(format)) return { supported: false, missing: [`format:${format}`] };
  const have = new Set(info?.features ?? []);
  const missing = FORMAT_FEATURES[format].filter((f) => !have.has(f));
  return { supported: missing.length === 0, missing };
}

function serializeMutationOption(optionsOrForecast, fallbackForecast) {
  if (optionsOrForecast && typeof optionsOrForecast === "object") {
    return JSON.stringify(optionsOrForecast);
  }
  if (typeof optionsOrForecast === "boolean") {
    return optionsOrForecast ? "1" : "";
  }
  return fallbackForecast ? "1" : "";
}

export class HledgerSession {
  #runtime = null;
  #instance = null;
  #fs = BridgeStorage;
  #handle = null;
  #finalizerToken = null;
  #loadToken = 0;
  #forecast = false;
  #format = null;
  #loadInfo = null;

  /**
   * Initialize a session.
   *
   * Options (all optional):
   * - `wasmUrl`: URL to `.wasm` or `.wasm.gz` (defaults relative to `import.meta.url`)
   * - `glueUrl`: URL to `hledger-wasm-final.js` (defaults relative to `import.meta.url`)
   * - `wasmBytes`: Pre-fetched ArrayBuffer / Uint8Array (raw WASM or gzipped)
   * - `fs`: Dedicated `VirtualFS` instance (isolates VFS & WASM instance from other sessions)
   * - `isolated`: `true` to create a fresh dedicated `VirtualFS` + WASM instance
   * - `wasiEnv`: Extra WASI environment variables (merged over `TZ` & `HOME=/`)
   * - `wasiShim`: Pre-loaded `@bjorn3/browser_wasi_shim` module
   * - `useDstRule`: `true` to synthesize a full POSIX DST TZ rule string
   * - `onProgress`: `({ loaded, total, url }) => void`
   * - `onStdout` / `onStderr`: `(line: string) => void`
   */
  static async init(options = {}) {
    const session = new HledgerSession();
    const runtime = await getRuntime(options);
    session.#runtime = runtime;
    session.#instance = runtime.instance;
    session.#fs = runtime.fs;
    return session;
  }

  get fs() {
    return this.#fs;
  }

  get isLoaded() {
    return this.#handle !== null;
  }

  /** The format of what is loaded ("journal" | "timeclock" | "timedot"), or null. */
  get format() {
    return this.#format;
  }

  /** What the engine reported about the load: { format, asOf?, utcOffsetMinutes?, parseMs?, txnCount?, fileCount? }. */
  get loadInfo() {
    return this.#loadInfo;
  }

  /** Lazily push updated local timezone into the WASM process if the device offset changed. */
  async #syncTimeZone() {
    const setTz = this.#instance?.exports?.setTimeZone;
    if (typeof setTz !== "function" || !this.#runtime) return;
    const current = this.#runtime.useDstRule ? posixTimeZoneRule() : posixTimeZone();
    if (current !== this.#runtime.lastTz) {
      await setTz(current);
      this.#runtime.lastTz = current;
    }
  }

  async setTimeZone(tzString) {
    const fn = this.#instance.exports.setTimeZone;
    if (typeof fn !== "function") {
      return { ok: false, unsupported: true, error: "This hledger engine build does not support dynamic setTimeZone." };
    }
    const res = JSON.parse(await fn(String(tzString)));
    if (res.ok && this.#runtime) {
      this.#runtime.lastTz = String(tzString);
    }
    return res;
  }

  // ---------------------------------------------------------------------------
  // Handle lifecycle (race-free & GC-safe)

  #registerHandle(handle) {
    if (handleFinalizer) {
      this.#finalizerToken = {};
      handleFinalizer.register(this, { instance: this.#instance, handle }, this.#finalizerToken);
    }
  }

  #unregisterHandle() {
    if (handleFinalizer && this.#finalizerToken) {
      handleFinalizer.unregister(this.#finalizerToken);
      this.#finalizerToken = null;
    }
  }

  async #freeCurrentHandle() {
    const h = this.#handle;
    if (h === null) return;
    // Clear state synchronously BEFORE yielding so concurrent callers can never double-free.
    this.#handle = null;
    this.#format = null;
    this.#loadInfo = null;
    this.#unregisterHandle();
    await this.#instance.exports.freeJournal(h);
  }

  async #adopt(result, myToken, format, forecast) {
    if (myToken !== this.#loadToken) {
      if (result.ok) await this.#instance.exports.freeJournal(result.handle);
      return { ok: false, error: "superseded by a newer load" };
    }
    await this.#freeCurrentHandle();
    // Re-check after awaiting freeJournal in case dispose() or a newer load ran while suspended.
    if (myToken !== this.#loadToken) {
      if (result.ok) await this.#instance.exports.freeJournal(result.handle);
      return { ok: false, error: "superseded by a newer load" };
    }
    if (result.ok) {
      this.#handle = result.handle;
      this.#forecast = forecast;
      this.#format = format;
      this.#loadInfo = {
        format,
        ...(result.asOf != null ? { asOf: result.asOf } : {}),
        ...(result.utcOffsetMinutes != null ? { utcOffsetMinutes: result.utcOffsetMinutes } : {}),
        ...(result.parseMs != null ? { parseMs: result.parseMs } : {}),
        ...(result.txnCount != null ? { txnCount: result.txnCount } : {}),
        ...(result.fileCount != null ? { fileCount: result.fileCount } : {}),
        ...(result.filePath != null ? { filePath: result.filePath } : {}),
      };
      this.#registerHandle(result.handle);
    }
    return result;
  }

  async dispose() {
    // Invalidate any in-flight loads so they free themselves instead of reviving a disposed session.
    ++this.#loadToken;
    await this.#freeCurrentHandle();
  }

  // ---------------------------------------------------------------------------
  // Loading files & CSV

  async loadFile(text, format, options = {}) {
    if (!INPUT_FORMATS.includes(format)) {
      return { ok: false, error: `Unsupported file format "${format}" (expected ${INPUT_FORMATS.join(", ")}).` };
    }
    const forecastOpt = format === "journal" ? (options.forecast ?? false) : false;
    const forecastFlag = Boolean(forecastOpt);
    const parseFile = this.#instance.exports.parseFile;
    if (typeof parseFile !== "function" && format !== "journal") {
      return { ok: false, unsupported: true, error: `This hledger engine build can't read ${format} files. It needs a build with parseFile.` };
    }
    const myToken = ++this.#loadToken;
    await this.#syncTimeZone();
    if (myToken !== this.#loadToken) {
      return { ok: false, error: "superseded by a newer load" };
    }
    const payloadOpts = { ...options, forecast: forecastOpt };
    const result = JSON.parse(
      typeof parseFile === "function"
        ? await parseFile(format, text, JSON.stringify(payloadOpts))
        : await this.#instance.exports.parseJournal(text, forecastFlag ? "1" : "")
    );
    return this.#adopt(result, myToken, format, forecastFlag);
  }

  loadTimeclock(text, options = {}) { return this.loadFile(text, "timeclock", options); }
  loadTimedot(text, options = {}) { return this.loadFile(text, "timedot", options); }

  async loadJournal(journalText, forecastOrOptions = false, extraOptions = null) {
    if (forecastOrOptions && typeof forecastOrOptions === "object") {
      return this.loadFile(journalText, "journal", forecastOrOptions);
    }
    if (extraOptions && typeof extraOptions === "object") {
      return this.loadFile(journalText, "journal", { ...extraOptions, forecast: Boolean(forecastOrOptions) });
    }
    const forecast = Boolean(forecastOrOptions);
    const myToken = ++this.#loadToken;
    await this.#syncTimeZone();
    if (myToken !== this.#loadToken) {
      return { ok: false, error: "superseded by a newer load" };
    }
    const result = JSON.parse(
      await this.#instance.exports.parseJournal(journalText, forecast ? "1" : "")
    );
    return this.#adopt(result, myToken, "journal", forecast);
  }

  async parseCsv(csvText, rulesText, optionsOrForecast = {}) {
    const myToken = ++this.#loadToken;
    await this.#syncTimeZone();
    if (myToken !== this.#loadToken) {
      return { ok: false, error: "superseded by a newer load" };
    }
    const opts =
      optionsOrForecast && typeof optionsOrForecast === "object"
        ? optionsOrForecast
        : {};
    const parseCsvText = this.#instance.exports.parseCsvText;
    let result;
    if (typeof parseCsvText === "function") {
      result = JSON.parse(await parseCsvText(csvText, rulesText, JSON.stringify(opts)));
    } else {
      const tmpRulesPath = `__hledger_tmp_rules_${++tmpCsvSeq}__.rules`;
      this.#fs.setFile(tmpRulesPath, rulesText);
      try {
        result = JSON.parse(await this.#instance.exports.parseCsv(csvText, tmpRulesPath));
      } finally {
        this.#fs.deleteFile(tmpRulesPath);
      }
    }
    return this.#adopt(result, myToken, "journal", false);
  }

  async parseCsvPreview(csvText, separator = "") {
    const fn = this.#instance.exports.parseCsvPreview;
    if (typeof fn !== "function") {
      return { ok: false, unsupported: true, error: "This hledger engine build does not support parseCsvPreview." };
    }
    return JSON.parse(await fn(csvText, separator));
  }

  // ---------------------------------------------------------------------------
  // Reports

  async runReport(name, query = "", options = null) {
    if (this.#handle === null) return { ok: false, error: "no journal loaded" };
    await this.#syncTimeZone();
    const withOpts = this.#instance.exports.runReportWithOptions;
    if (options && typeof options === "object" && Object.keys(options).length > 0) {
      if (typeof withOpts !== "function") {
        return { ok: false, unsupported: true, error: "This hledger engine build does not support report options." };
      }
      return JSON.parse(await withOpts(this.#handle, name, query, JSON.stringify(options)));
    }
    return JSON.parse(await this.#instance.exports.runReport(this.#handle, name, query));
  }

  async accounts(query = "", options = null) { return this.runReport("accounts", query, options); }
  async balance(query = "", options = null) { return this.runReport("balance", query, options); }
  async multiBalance(query = "", options = null) { return this.runReport("multibalance", query, options); }
  async check(query = "", options = null) { return this.runReport("check", query, options); }
  async checkStrict(query = "", options = null) { return this.runReport("checkstrict", query, options); }
  async register(query = "", options = null) { return this.runReport("register", query, options); }
  async aregister(query = "", options = null) { return this.runReport("aregister", query, options); }
  async print(query = "", options = null) { return this.runReport("print", query, options); }
  async printText(query = "", options = null) { return this.runReport("printtext", query, options); }
  async prices(query = "", options = null) { return this.runReport("prices", query, options); }
  async payees(query = "", options = null) { return this.runReport("payees", query, options); }
  async commodities(query = "", options = null) { return this.runReport("commodities", query, options); }
  async tags(query = "", options = null) { return this.runReport("tags", query, options); }
  async descriptions(query = "", options = null) { return this.runReport("descriptions", query, options); }
  async codes(query = "", options = null) { return this.runReport("codes", query, options); }
  async notes(query = "", options = null) { return this.runReport("notes", query, options); }
  async files() { return this.runReport("files", ""); }
  async accountTypes() { return this.runReport("accounttypes", ""); }
  async stats(query = "", options = null) { return this.runReport("stats", query, options); }
  async activity(query = "", options = null) { return this.runReport("activity", query, options); }
  async holdings(query = "", options = null) { return this.runReport("holdings", query, options); }
  async lots(query = "", options = null) { return this.runReport("lots", query, options); }
  async roi(query = "", options = null) { return this.runReport("roi", query, options); }
  async close(query = "", options = null) { return this.runReport("close", query, options); }
  async balancesheet(query = "", options = null) { return this.runReport("balancesheet", query, options); }
  async balancesheetequity(query = "", options = null) { return this.runReport("balancesheetequity", query, options); }
  async incomestatement(query = "", options = null) { return this.runReport("incomestatement", query, options); }
  async cashflow(query = "", options = null) { return this.runReport("cashflow", query, options); }
  async budget(query = "", options = null) { return this.runReport("budget", query, options); }
  async chart(reportName = "balance", query = "", options = {}) {
    return this.runReport("chart", query, { ...options, chartReport: reportName });
  }

  // ---------------------------------------------------------------------------
  // Journal, Directives & Source-Level Time Inspection

  async getJournalJSON() {
    if (!this.isLoaded) return { ok: false, error: "no journal loaded" };
    return JSON.parse(await this.#instance.exports.getJournalJSON(this.#handle));
  }

  async getDirectives() {
    if (!this.isLoaded) return { ok: false, error: "no journal loaded" };
    const fn = this.#instance.exports.getDirectives;
    if (typeof fn !== "function") {
      return { ok: false, unsupported: true, error: "This hledger engine build does not support getDirectives." };
    }
    return JSON.parse(await fn(this.#handle));
  }

  async inspectTimeclock(text, options = {}) {
    const fn = this.#instance.exports.inspectTimeclock;
    if (typeof fn !== "function") {
      return { ok: false, unsupported: true, error: "This hledger engine build does not support inspectTimeclock." };
    }
    await this.#syncTimeZone();
    const optsStr = options && Object.keys(options).length > 0 ? JSON.stringify(options) : "";
    return JSON.parse(await fn(text, optsStr));
  }

  async inspectTimedot(text) {
    const fn = this.#instance.exports.inspectTimedot;
    if (typeof fn !== "function") {
      return { ok: false, unsupported: true, error: "This hledger engine build does not support inspectTimedot." };
    }
    return JSON.parse(await fn(text));
  }

  // ---------------------------------------------------------------------------
  // Mutations, Preview & Formatting

  #notJournal() {
    return this.#format !== "journal"
      ? { ok: false, error: `This is a ${this.#format} file. Transaction edits only apply to journals; time files are edited as text.` }
      : null;
  }

  async balanceTransaction(txnText, optionsOrForecast) {
    if (!this.isLoaded) return { ok: false, error: "no journal loaded" };
    if (this.#notJournal()) return this.#notJournal();
    await this.#syncTimeZone();
    return JSON.parse(
      await this.#instance.exports.balanceTransaction(
        this.#handle,
        txnText,
        serializeMutationOption(optionsOrForecast, this.#forecast)
      )
    );
  }

  async previewTransaction(txnText, optionsOrForecast) {
    if (!this.isLoaded) return { ok: false, error: "no journal loaded" };
    if (this.#notJournal()) return this.#notJournal();
    const fn = this.#instance.exports.previewTransaction;
    if (typeof fn !== "function") {
      return { ok: false, unsupported: true, error: "This hledger engine build does not support previewTransaction." };
    }
    await this.#syncTimeZone();
    return JSON.parse(
      await fn(this.#handle, txnText, serializeMutationOption(optionsOrForecast, this.#forecast))
    );
  }

  async formatTransaction(txnObj) {
    const fn = this.#instance.exports.formatTransaction;
    if (typeof fn !== "function") {
      return { ok: false, unsupported: true, error: "This hledger engine build does not support formatTransaction." };
    }
    return JSON.parse(await fn(JSON.stringify(txnObj)));
  }

  async updateTransaction(index, txnText, optionsOrForecast) {
    if (!this.isLoaded) return { ok: false, error: "no journal loaded" };
    if (this.#notJournal()) return this.#notJournal();
    await this.#syncTimeZone();
    return JSON.parse(
      await this.#instance.exports.updateTransaction(
        this.#handle,
        index,
        txnText,
        serializeMutationOption(optionsOrForecast, this.#forecast)
      )
    );
  }

  async updateTransactionInFile(index, txnText, optionsOrForecast) {
    if (!this.isLoaded) return { ok: false, error: "no journal loaded" };
    if (this.#notJournal()) return this.#notJournal();
    const fn = this.#instance.exports.updateTransactionInFile;
    if (typeof fn !== "function") {
      return { ok: false, unsupported: true, error: "This hledger engine build does not support updateTransactionInFile." };
    }
    await this.#syncTimeZone();
    return JSON.parse(
      await fn(
        this.#handle,
        index,
        txnText,
        serializeMutationOption(optionsOrForecast, this.#forecast)
      )
    );
  }

  async deleteTransaction(index, optionsOrForecast) {
    if (!this.isLoaded) return { ok: false, error: "no journal loaded" };
    if (this.#notJournal()) return this.#notJournal();
    await this.#syncTimeZone();
    return JSON.parse(
      await this.#instance.exports.deleteTransaction(
        this.#handle,
        index,
        serializeMutationOption(optionsOrForecast, this.#forecast)
      )
    );
  }

  async deleteTransactions(indices, optionsOrForecast) {
    if (!this.isLoaded) return { ok: false, error: "no journal loaded" };
    if (this.#notJournal()) return this.#notJournal();
    const fn = this.#instance.exports.deleteTransactions;
    if (typeof fn !== "function") {
      return { ok: false, unsupported: true, error: "This hledger engine build can't delete several transactions at once." };
    }
    await this.#syncTimeZone();
    return JSON.parse(
      await fn(
        this.#handle,
        JSON.stringify(indices),
        serializeMutationOption(optionsOrForecast, this.#forecast)
      )
    );
  }

  async deleteTransactionsInFile(indices, optionsOrForecast) {
    if (!this.isLoaded) return { ok: false, error: "no journal loaded" };
    if (this.#notJournal()) return this.#notJournal();
    const fn = this.#instance.exports.deleteTransactionsInFile;
    if (typeof fn !== "function") {
      return { ok: false, unsupported: true, error: "This hledger engine build does not support deleteTransactionsInFile." };
    }
    await this.#syncTimeZone();
    return JSON.parse(
      await fn(
        this.#handle,
        JSON.stringify(indices),
        serializeMutationOption(optionsOrForecast, this.#forecast)
      )
    );
  }

  // ---------------------------------------------------------------------------
  // Engine Info & Observability

  async engineInfo() {
    const fn = this.#instance.exports.engineInfo;
    if (typeof fn !== "function") return { ok: true, bridgeVersion: 1, hledgerLib: null, features: [] };
    await this.#syncTimeZone();
    return JSON.parse(await fn());
  }

  async memoryStats() {
    const memoryBytes = this.#instance?.exports?.memory?.buffer?.byteLength ?? null;
    const statsFn = this.#instance?.exports?.engineStats;
    const engineStats = typeof statsFn === "function" ? JSON.parse(await statsFn()) : null;
    return {
      ok: true,
      wasmMemoryBytes: memoryBytes,
      activeHandles: engineStats?.activeHandles ?? null,
      isLoaded: this.isLoaded,
      format: this.#format,
    };
  }
}

export { HledgerWorkerSession } from "./worker-session.js";
