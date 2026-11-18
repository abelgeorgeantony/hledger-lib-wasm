const isLocalDev =
  window.location.protocol === "file:" ||
  window.location.hostname === "localhost" ||
  window.location.hostname === "127.0.0.1";

const wasmUrlPrefix = isLocalDev
  ? "http://localhost:5001/wasm/"
  : "https://cdn.jsdelivr.net/gh/abelgeorgeantony/hledger-lib-wasm@main/wasm/";


import { createWasiEnvironment, BridgeStorage } from "./storage.js";
const { default: ghc_wasm_jsffi } = await import(`${wasmUrlPrefix}hledger-wasm-final.js`);

// Shared across every HledgerSession — instantiating the WASM module is
// expensive and has no per-session state of its own (all session state
// lives in Haskell's journalTable, keyed by handle), so it only needs to
// happen once for the whole page, no matter how many sessions exist.
let sharedInstancePromise = null;

function getSharedInstance() {
  if (!sharedInstancePromise) {
    sharedInstancePromise = (async () => {
      // Get the fully configured WASI instance from our unified storage module
      const wasi = createWasiEnvironment();
      const instance_exports = {};

      const compressed = await fetch((wasmUrlPrefix + "hledger-wasm-final.wasm.gz"));
      const decompressed = compressed.body.pipeThrough(new DecompressionStream("gzip"));
      const bytes = await new Response(decompressed).arrayBuffer();

      const { instance } = await WebAssembly.instantiate(bytes, {
        wasi_snapshot_preview1: wasi.wasiImport,
        ghc_wasm_jsffi: ghc_wasm_jsffi(instance_exports),
      });

      Object.assign(instance_exports, instance.exports);
      wasi.initialize(instance);

      return instance;
    })();
  }
  return sharedInstancePromise;
}

export class HledgerSession {
  #instance = null;
  #handle = null;
  #loadToken = 0;
  #forecast = false;

  // Constructors can't be async in JS, so creation goes through this
  // factory instead — the class is unusable until the shared WASM
  // instance has finished loading.
  static async init() {
    const session = new HledgerSession();
    session.#instance = await getSharedInstance();
    return session;
  }

  // Expose the virtual filesystem cleanly to the frontend application
  get fs() {
    return BridgeStorage;
  }

  get isLoaded() {
    return this.#handle !== null;
  }

  async loadJournal(journalText, forecast = false) {
    const myToken = ++this.#loadToken;
    const result = JSON.parse(
      await this.#instance.exports.parseJournal(journalText, forecast ? "1" : "")
    );

    if (myToken !== this.#loadToken) {
      // A newer loadJournal call started while we were parsing — we lost the race.
      // Free what we just parsed instead of leaking it, and don't touch #handle.
      if (result.ok) await this.#instance.exports.freeJournal(result.handle);
      return { ok: false, error: "superseded by a newer load" };
    }

    await this.#freeCurrentHandle();
    if (result.ok) {
      this.#handle = result.handle;
      this.#forecast = forecast;
    }
    return result;
  }


  async #runReport(name, query = "") {
    if (this.#handle === null) return { ok: false, error: "no journal loaded" };
    return JSON.parse(await this.#instance.exports.runReport(this.#handle, name, query));
  }

  async accounts(query = "") { return this.#runReport("accounts", query); }
  async balance(query = "") { return this.#runReport("balance", query); }
  async check(query = "") { return this.#runReport("check", query); }
  async checkStrict(query = "") { return this.#runReport("checkstrict", query); }
  async register(query = "") { return this.#runReport("register", query); }
  async print(query = "") { return this.#runReport("print", query); }
  async printText(query = "") { return this.#runReport("printtext", query); }
  async prices(query = "") { return this.#runReport("prices", query); }
  async payees(query = "") { return this.#runReport("payees", query); }
  async commodities(query = "") { return this.#runReport("commodities", query); }
  async tags(query = "") { return this.#runReport("tags", query); }
  async balancesheet(query = "") { return this.#runReport("balancesheet", query); }
  async incomestatement(query = "") { return this.#runReport("incomestatement", query); }
  async cashflow(query = "") { return this.#runReport("cashflow", query); }
  async budget(query = "") { return this.#runReport("budget", query); }

  // The account type hledger resolved for every account that has postings:
  // { ok, data: [{ account, type }] }, type === null when the account is unclassified.
  // (Requires a build with the "account-types" feature; older builds answer "unknown report".)
  async accountTypes() { return this.#runReport("accounttypes", ""); }

  /**
   * What the loaded WASM build can do: { ok, bridgeVersion, hledgerLib, features: [...] }.
   * A build that predates engineInfo resolves { ok:true, bridgeVersion:1, features:[] } so the
   * frontend can refuse to trust behaviour older builds get wrong instead of guessing.
   */
  async engineInfo() {
    const fn = this.#instance.exports.engineInfo;
    if (typeof fn !== "function") return { ok: true, bridgeVersion: 1, hledgerLib: null, features: [] };
    return JSON.parse(await fn());
  }


  async #freeCurrentHandle() {
    if (this.#handle !== null) {
      await this.#instance.exports.freeJournal(this.#handle);
      this.#handle = null;
    }
  }

  async dispose() {
    await this.#freeCurrentHandle();
  }


  async parseCsv(csvText, rulesText, forecast = false) {
    this.fs.setFile("rules.csv.rules", rulesText);
    const myToken = ++this.#loadToken;
    const result = JSON.parse(await this.#instance.exports.parseCsv(csvText, "rules.csv.rules"));
    // same stale-result guard as loadJournal
    if (myToken !== this.#loadToken) {
      if (result.ok) await this.#instance.exports.freeJournal(result.handle);
      return { ok: false, error: "superseded by a newer load" };
    }
    await this.#freeCurrentHandle();
    if (result.ok) this.#handle = result.handle;
    return result;
  }

  async balanceTransaction(txnText) {
    if (!this.isLoaded) return { ok: false, error: "no journal loaded" };
    const result = JSON.parse(
      await this.#instance.exports.balanceTransaction(this.#handle, txnText, this.#forecast ? "1" : "")
    );
    return result;
  }

  async updateTransaction(index, txnText) {
    if (!this.isLoaded) return { ok: false, error: "no journal loaded" };

    const result = JSON.parse(
      await this.#instance.exports.updateTransaction(this.#handle, index, txnText, this.#forecast ? "1" : "")
    );

    return result;
  }

  async deleteTransaction(index) {
    if (!this.isLoaded) return { ok: false, error: "no journal loaded" };

    const result = JSON.parse(
      await this.#instance.exports.deleteTransaction(this.#handle, index, this.#forecast ? "1" : "")
    );

    return result;
  }


  /**
   * Deletes several transactions in ONE atomic engine call. `indices` are transaction ids
   * (as returned by getJournalJSON) relative to the journal as currently loaded. On success
   * resolves { ok:true, rawText, deleted }; on any failure nothing is changed.
   */
  async deleteTransactions(indices) {
    if (!this.isLoaded) return { ok: false, error: "no journal loaded" };
    const fn = this.#instance.exports.deleteTransactions;
    if (typeof fn !== "function") {
      return { ok: false, unsupported: true, error: "This hledger engine build can't delete several transactions at once." };
    }
    return JSON.parse(await fn(this.#handle, JSON.stringify(indices), this.#forecast ? "1" : ""));
  }

  async getJournalJSON() {
    if (!this.isLoaded) return { ok: false, error: "no journal loaded" };

    // Call the newly exported WASM function using the encapsulated handle
    const result = JSON.parse(
      await this.#instance.exports.getJournalJSON(this.#handle)
    );

    return result;
  }
}