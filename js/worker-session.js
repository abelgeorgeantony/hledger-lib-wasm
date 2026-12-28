// hledger-lib-wasm/js/worker-session.js
// Async proxy mirroring HledgerSession over a dedicated Web Worker (or custom MessagePort/Worker).
// Supports serialized RPC, AbortSignal cancellation of queued calls, and clean terminate().

const DEFAULT_WORKER_URL = new URL("./worker.js", import.meta.url);

function createAbortError(signal) {
  const reason = signal?.reason;
  if (reason instanceof Error) return reason;
  const err = new Error(typeof reason === "string" ? reason : "The operation was aborted.");
  err.name = "AbortError";
  return err;
}

export class HledgerWorkerSession {
  #worker = null;
  #terminated = false;
  #nextId = 1;
  #pending = new Map();
  #queue = [];
  #inFlight = false;
  #isLoaded = false;
  #format = null;
  #loadInfo = null;
  #onProgress = null;
  #onStdout = null;
  #onStderr = null;
  #fsProxy = null;

  /**
   * Spawn a dedicated module Worker running `js/worker.js` and initialize `HledgerSession` inside it.
   *
   * Options:
   * - All serializable `HledgerSession.init()` options (`wasmUrl`, `glueUrl`, `wasmBytes`, `wasiEnv`, `useDstRule`)
   * - `workerUrl`: override URL to `worker.js`
   * - `worker`: pass a pre-constructed Worker (useful for bundlers or tests)
   * - `onProgress`, `onStdout`, `onStderr`: event callbacks forwarded from the worker
   * - `signal`: optional `AbortSignal` to cancel initialization
   */
  static async init(options = {}) {
    const {
      worker: customWorker,
      workerUrl = DEFAULT_WORKER_URL,
      onProgress = null,
      onStdout = null,
      onStderr = null,
      signal = null,
      ...initOpts
    } = options;

    if (signal?.aborted) {
      throw createAbortError(signal);
    }

    let worker = customWorker;
    if (!worker) {
      if (typeof globalThis.Worker !== "function") {
        throw new Error(
          "Web Worker API is not available in this runtime. Use HledgerSession.init() directly or pass a custom { worker }."
        );
      }
      worker = new globalThis.Worker(workerUrl, { type: "module" });
    }

    const session = new HledgerWorkerSession(worker, { onProgress, onStdout, onStderr });
    try {
      await session.#send({ type: "init", options: initOpts }, signal);
      return session;
    } catch (err) {
      session.terminate();
      throw err;
    }
  }

  constructor(worker, { onProgress, onStdout, onStderr }) {
    this.#worker = worker;
    this.#onProgress = onProgress;
    this.#onStdout = onStdout;
    this.#onStderr = onStderr;

    const onMessage = (event) => this.#handleMessage(event?.data ?? event);
    const onError = (err) => this.#failAll(err instanceof Error ? err : new Error(err?.message ?? "Worker error"));

    if (typeof worker.addEventListener === "function") {
      worker.addEventListener("message", onMessage);
      worker.addEventListener("error", onError);
    } else if (typeof worker.on === "function") {
      worker.on("message", onMessage);
      worker.on("error", onError);
    }

    this.#fsProxy = Object.freeze({
      setFile: (path, content, signal) => this.#send({ type: "fs", method: "setFile", args: [path, content] }, signal),
      setFiles: (entries, signal) => {
        const plain = entries instanceof Map ? Array.from(entries.entries()) : entries;
        return this.#send({ type: "fs", method: "setFiles", args: [plain] }, signal);
      },
      getFile: (path, signal) => this.#send({ type: "fs", method: "getFile", args: [path] }, signal),
      getBytes: (path, signal) => this.#send({ type: "fs", method: "getBytes", args: [path] }, signal),
      hasFile: (path, signal) => this.#send({ type: "fs", method: "hasFile", args: [path] }, signal),
      deleteFile: (path, signal) => this.#send({ type: "fs", method: "deleteFile", args: [path] }, signal),
      renameFile: (oldPath, newPath, signal) => this.#send({ type: "fs", method: "renameFile", args: [oldPath, newPath] }, signal),
      stat: (path, signal) => this.#send({ type: "fs", method: "stat", args: [path] }, signal),
      clear: (signal) => this.#send({ type: "fs", method: "clear", args: [] }, signal),
      list: (prefix = "", signal) => this.#send({ type: "fs", method: "list", args: [prefix] }, signal),
    });
  }

  get fs() { return this.#fsProxy; }
  get isLoaded() { return this.#isLoaded; }
  get format() { return this.#format; }
  get loadInfo() { return this.#loadInfo; }
  get terminated() { return this.#terminated; }

  #handleMessage(msg) {
    if (!msg || typeof msg !== "object") return;
    if (msg.event === "progress") { this.#onProgress?.(msg.data); return; }
    if (msg.event === "stdout") { this.#onStdout?.(msg.data); return; }
    if (msg.event === "stderr") { this.#onStderr?.(msg.data); return; }

    if (msg.state) {
      this.#isLoaded = Boolean(msg.state.isLoaded);
      this.#format = msg.state.format ?? null;
      this.#loadInfo = msg.state.loadInfo ?? null;
    }

    const pending = this.#pending.get(msg.id);
    if (!pending) return;
    this.#pending.delete(msg.id);
    pending.cleanup();
    this.#inFlight = false;

    if (msg.ok) pending.resolve(msg.result);
    else pending.reject(new Error(msg.error ?? "Worker call failed"));

    this.#pump();
  }

  #failAll(error) {
    for (const [, p] of this.#pending) {
      p.cleanup();
      p.reject(error);
    }
    this.#pending.clear();
    for (const item of this.#queue) {
      item.cleanup();
      item.reject(error);
    }
    this.#queue.length = 0;
    this.#inFlight = false;
  }

  #send(payload, signal = null) {
    if (this.#terminated) {
      return Promise.reject(new Error("HledgerWorkerSession has been terminated"));
    }
    if (signal?.aborted) {
      return Promise.reject(createAbortError(signal));
    }

    return new Promise((resolve, reject) => {
      const id = this.#nextId++;
      const entry = {
        id,
        payload,
        resolve,
        reject,
        aborted: false,
        cleanup: () => {},
      };

      if (signal) {
        const onAbort = () => {
          entry.aborted = true;
          const idx = this.#queue.indexOf(entry);
          if (idx !== -1) {
            this.#queue.splice(idx, 1);
            entry.cleanup();
            reject(createAbortError(signal));
          } else if (this.#pending.has(id)) {
            this.#pending.delete(id);
            entry.cleanup();
            reject(createAbortError(signal));
          }
        };
        signal.addEventListener("abort", onAbort, { once: true });
        entry.cleanup = () => signal.removeEventListener("abort", onAbort);
      }

      this.#queue.push(entry);
      this.#pump();
    });
  }

  #pump() {
    if (this.#inFlight || this.#terminated) return;
    while (this.#queue.length > 0) {
      const next = this.#queue.shift();
      if (next.aborted) continue;
      this.#inFlight = true;
      this.#pending.set(next.id, next);
      this.#worker.postMessage({ id: next.id, ...next.payload });
      return;
    }
  }

  #call(method, args = [], signal = null) {
    return this.#send({ type: "call", method, args }, signal);
  }

  // Mirror of every HledgerSession async method (with optional trailing AbortSignal support via signal)
  loadFile(text, format, options = {}, signal = null) { return this.#call("loadFile", [text, format, options], signal); }
  loadTimeclock(text, options = {}, signal = null) { return this.#call("loadTimeclock", [text, options], signal); }
  loadTimedot(text, options = {}, signal = null) { return this.#call("loadTimedot", [text, options], signal); }
  loadJournal(text, forecastOrOptions = false, extraOptionsOrSignal = null, maybeSignal = null) {
    if (extraOptionsOrSignal && typeof extraOptionsOrSignal === "object" && !("aborted" in extraOptionsOrSignal)) {
      return this.#call("loadJournal", [text, forecastOrOptions, extraOptionsOrSignal], maybeSignal);
    }
    return this.#call("loadJournal", [text, forecastOrOptions], extraOptionsOrSignal ?? maybeSignal);
  }
  parseCsv(csvText, rulesText, options = {}, signal = null) { return this.#call("parseCsv", [csvText, rulesText, options], signal); }
  parseCsvPreview(csvText, separator = "", signal = null) { return this.#call("parseCsvPreview", [csvText, separator], signal); }

  runReport(name, query = "", options = null, signal = null) { return this.#call("runReport", [name, query, options], signal); }
  accounts(query = "", options = null, signal = null) { return this.#call("accounts", [query, options], signal); }
  balance(query = "", options = null, signal = null) { return this.#call("balance", [query, options], signal); }
  multiBalance(query = "", options = null, signal = null) { return this.#call("multiBalance", [query, options], signal); }
  check(query = "", options = null, signal = null) { return this.#call("check", [query, options], signal); }
  checkStrict(query = "", options = null, signal = null) { return this.#call("checkStrict", [query, options], signal); }
  register(query = "", options = null, signal = null) { return this.#call("register", [query, options], signal); }
  aregister(query = "", options = null, signal = null) { return this.#call("aregister", [query, options], signal); }
  print(query = "", options = null, signal = null) { return this.#call("print", [query, options], signal); }
  printText(query = "", options = null, signal = null) { return this.#call("printText", [query, options], signal); }
  prices(query = "", options = null, signal = null) { return this.#call("prices", [query, options], signal); }
  payees(query = "", options = null, signal = null) { return this.#call("payees", [query, options], signal); }
  commodities(query = "", options = null, signal = null) { return this.#call("commodities", [query, options], signal); }
  tags(query = "", options = null, signal = null) { return this.#call("tags", [query, options], signal); }
  descriptions(query = "", options = null, signal = null) { return this.#call("descriptions", [query, options], signal); }
  codes(query = "", options = null, signal = null) { return this.#call("codes", [query, options], signal); }
  notes(query = "", options = null, signal = null) { return this.#call("notes", [query, options], signal); }
  files(signal = null) { return this.#call("files", [], signal); }
  accountTypes(signal = null) { return this.#call("accountTypes", [], signal); }
  stats(query = "", options = null, signal = null) { return this.#call("stats", [query, options], signal); }
  activity(query = "", options = null, signal = null) { return this.#call("activity", [query, options], signal); }
  holdings(query = "", options = null, signal = null) { return this.#call("holdings", [query, options], signal); }
  lots(query = "", options = null, signal = null) { return this.#call("lots", [query, options], signal); }
  roi(query = "", options = null, signal = null) { return this.#call("roi", [query, options], signal); }
  close(query = "", options = null, signal = null) { return this.#call("close", [query, options], signal); }
  balancesheet(query = "", options = null, signal = null) { return this.#call("balancesheet", [query, options], signal); }
  balancesheetequity(query = "", options = null, signal = null) { return this.#call("balancesheetequity", [query, options], signal); }
  incomestatement(query = "", options = null, signal = null) { return this.#call("incomestatement", [query, options], signal); }
  cashflow(query = "", options = null, signal = null) { return this.#call("cashflow", [query, options], signal); }
  budget(query = "", options = null, signal = null) { return this.#call("budget", [query, options], signal); }
  chart(reportName = "balance", query = "", options = {}, signal = null) { return this.#call("chart", [reportName, query, options], signal); }

  getJournalJSON(signal = null) { return this.#call("getJournalJSON", [], signal); }
  getDirectives(signal = null) { return this.#call("getDirectives", [], signal); }
  inspectTimeclock(text, options = {}, signal = null) { return this.#call("inspectTimeclock", [text, options], signal); }
  inspectTimedot(text, signal = null) { return this.#call("inspectTimedot", [text], signal); }

  balanceTransaction(txnText, optionsOrForecast, signal = null) { return this.#call("balanceTransaction", [txnText, optionsOrForecast], signal); }
  previewTransaction(txnText, optionsOrForecast, signal = null) { return this.#call("previewTransaction", [txnText, optionsOrForecast], signal); }
  formatTransaction(txnObj, signal = null) { return this.#call("formatTransaction", [txnObj], signal); }
  updateTransaction(index, txnText, optionsOrForecast, signal = null) { return this.#call("updateTransaction", [index, txnText, optionsOrForecast], signal); }
  updateTransactionInFile(index, txnText, optionsOrForecast, signal = null) { return this.#call("updateTransactionInFile", [index, txnText, optionsOrForecast], signal); }
  deleteTransaction(index, optionsOrForecast, signal = null) { return this.#call("deleteTransaction", [index, optionsOrForecast], signal); }
  deleteTransactions(indices, optionsOrForecast, signal = null) { return this.#call("deleteTransactions", [indices, optionsOrForecast], signal); }
  deleteTransactionsInFile(indices, optionsOrForecast, signal = null) { return this.#call("deleteTransactionsInFile", [indices, optionsOrForecast], signal); }

  engineInfo(signal = null) { return this.#call("engineInfo", [], signal); }
  memoryStats(signal = null) { return this.#call("memoryStats", [], signal); }
  setTimeZone(tzString, signal = null) { return this.#call("setTimeZone", [tzString], signal); }
  dispose(signal = null) { return this.#call("dispose", [], signal); }

  terminate() {
    if (this.#terminated) return;
    this.#terminated = true;
    this.#isLoaded = false;
    this.#format = null;
    this.#loadInfo = null;
    this.#failAll(new Error("HledgerWorkerSession terminated"));
    if (typeof this.#worker?.terminate === "function") {
      this.#worker.terminate();
    }
    this.#worker = null;
  }
}
