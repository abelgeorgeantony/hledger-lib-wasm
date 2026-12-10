// hledger-lib-wasm/js/worker.js
// Dedicated Web Worker (or Node worker_threads) host for HledgerSession.
// Runs WASM parsing, reports, and VFS off the UI thread with serialized RPC.

import { HledgerSession, VirtualFS } from "./hledger.js";

let session = null;
let chain = Promise.resolve();

const ALLOWED_SESSION_METHODS = new Set([
  "loadFile",
  "loadTimeclock",
  "loadTimedot",
  "loadJournal",
  "parseCsv",
  "parseCsvPreview",
  "runReport",
  "accounts",
  "balance",
  "multiBalance",
  "check",
  "checkStrict",
  "register",
  "aregister",
  "print",
  "printText",
  "prices",
  "payees",
  "commodities",
  "tags",
  "descriptions",
  "codes",
  "notes",
  "files",
  "accountTypes",
  "stats",
  "activity",
  "holdings",
  "lots",
  "roi",
  "close",
  "balancesheet",
  "balancesheetequity",
  "incomestatement",
  "cashflow",
  "budget",
  "chart",
  "getJournalJSON",
  "getDirectives",
  "inspectTimeclock",
  "inspectTimedot",
  "balanceTransaction",
  "previewTransaction",
  "formatTransaction",
  "updateTransaction",
  "updateTransactionInFile",
  "deleteTransaction",
  "deleteTransactions",
  "deleteTransactionsInFile",
  "engineInfo",
  "memoryStats",
  "setTimeZone",
  "dispose",
]);

const ALLOWED_FS_METHODS = new Set([
  "setFile",
  "setFiles",
  "getFile",
  "getBytes",
  "hasFile",
  "deleteFile",
  "renameFile",
  "stat",
  "clear",
  "list",
]);

function post(msg) {
  if (typeof self !== "undefined" && typeof self.postMessage === "function") {
    self.postMessage(msg);
  }
}

function snapshotState() {
  if (!session) return { isLoaded: false, format: null, loadInfo: null };
  return {
    isLoaded: session.isLoaded,
    format: session.format,
    loadInfo: session.loadInfo,
  };
}

async function handleMessage(data) {
  const { id, type, method, args = [], options = {} } = data ?? {};
  if (id === undefined) return;

  try {
    if (type === "init") {
      const fs = new VirtualFS();
      session = await HledgerSession.init({
        ...options,
        fs,
        onProgress: (ev) => post({ event: "progress", data: ev }),
        onStdout: (line) => post({ event: "stdout", data: line }),
        onStderr: (line) => post({ event: "stderr", data: line }),
      });
      post({ id, ok: true, result: snapshotState(), state: snapshotState() });
      return;
    }

    if (!session) {
      post({ id, ok: false, error: "Worker session has not been initialized" });
      return;
    }

    if (type === "fs") {
      if (!ALLOWED_FS_METHODS.has(method)) {
        post({ id, ok: false, error: `Unknown fs method: ${method}` });
        return;
      }
      const result = session.fs[method](...args);
      post({ id, ok: true, result, state: snapshotState() });
      return;
    }

    if (type === "call") {
      if (!ALLOWED_SESSION_METHODS.has(method)) {
        post({ id, ok: false, error: `Unknown session method: ${method}` });
        return;
      }
      const result = await session[method](...args);
      post({ id, ok: true, result, state: snapshotState() });
      return;
    }

    post({ id, ok: false, error: `Unknown worker message type: ${type}` });
  } catch (err) {
    post({
      id,
      ok: false,
      error: err instanceof Error ? err.message : String(err),
      state: snapshotState(),
    });
  }
}

if (typeof self !== "undefined" && typeof self.addEventListener === "function") {
  self.addEventListener("message", (event) => {
    chain = chain.then(() => handleMessage(event.data));
  });
}

export { handleMessage };
