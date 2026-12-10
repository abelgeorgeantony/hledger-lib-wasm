// Tests for Bridge v4 JS runtime: environment-agnostic init, onProgress, raw/gzip magic detection,
// hierarchical VirtualFS, per-session isolation, dynamic TZ & DST rule synthesis,
// async dispose/load race safety, memoryStats, and HledgerWorkerSession (with AbortSignal & terminate).
import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { gunzipSync } from "node:zlib";
import { resolve, dirname } from "node:path";
import { fileURLToPath } from "node:url";

import {
  HledgerSession,
  HledgerWorkerSession,
  VirtualFS,
  posixTimeZone,
  posixTimeZoneRule,
} from "../js/hledger.js";
import { handleMessage } from "../js/worker.js";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const gzPath = resolve(root, "wasm/hledger-wasm-final.wasm.gz");

test("HledgerSession.init works in Node with zero window shim, supports onProgress and raw/gzip wasmBytes", async () => {
  assert.equal(typeof globalThis.window, "undefined", "must not require globalThis.window");

  const progressEvents = [];
  const s1 = await HledgerSession.init({
    isolated: true,
    onProgress: (ev) => progressEvents.push(ev),
  });
  assert.ok(progressEvents.length > 0, "onProgress fired during init");
  assert.ok(progressEvents.at(-1).loaded > 0);

  const info = await s1.engineInfo();
  assert.equal(info.ok, true);
  assert.equal(info.bridgeVersion, 4);
  await s1.dispose();

  // Raw (already-decompressed) wasmBytes auto-detected via 0x00 0x61 0x73 0x6d magic
  const rawWasm = gunzipSync(readFileSync(gzPath));
  const s2 = await HledgerSession.init({ wasmBytes: rawWasm });
  const loaded = await s2.loadJournal("2026-01-01 Test\n    a  $1\n    b\n");
  assert.equal(loaded.ok, true, loaded.error);
  await s2.dispose();
});

test("Hierarchical VirtualFS: nested directories, path normalization, convenience methods, and per-session isolation", async () => {
  const fsA = new VirtualFS();
  const fsB = new VirtualFS();

  // Path normalization and traversal rejection
  assert.throws(() => fsA.setFile("../escape.journal", "x"), /not allowed/);
  assert.throws(() => fsA.setFile("", "x"), /empty/);
  fsA.setFile("/2026/q1/jan.journal", "2026-01-10 Jan\n    assets:bank  $100\n    equity:open\n");
  fsA.setFile("./2026/q1/feb.journal", "2026-02-10 Feb\n    assets:bank  $200\n    equity:open\n");

  assert.equal(fsA.hasFile("2026/q1/jan.journal"), true);
  assert.equal(fsA.hasFile("/2026/q1/jan.journal"), true);
  assert.deepStrictEqual(fsA.stat("2026/q1"), { type: "directory", path: "2026/q1", size: 0 });
  assert.equal(fsA.stat("2026/q1/jan.journal").type, "file");
  assert.deepStrictEqual(fsA.list("2026/q1"), ["2026/q1/feb.journal", "2026/q1/jan.journal"]);

  assert.equal(fsA.renameFile("2026/q1/feb.journal", "2026/q1/february.journal"), true);
  assert.equal(fsA.hasFile("2026/q1/feb.journal"), false);
  assert.equal(fsA.hasFile("2026/q1/february.journal"), true);

  // Per-session VFS isolation: fsA and fsB cannot see each other's files
  fsB.setFile("2026/q1/jan.journal", "2026-01-10 From B\n    assets:bank  $999\n    equity:open\n");

  const sA = await HledgerSession.init({ fs: fsA });
  const sB = await HledgerSession.init({ fs: fsB });

  assert.equal((await sA.loadJournal("include 2026/q1/jan.journal\ninclude 2026/q1/february.journal\n")).ok, true);
  assert.equal((await sB.loadJournal("include 2026/q1/jan.journal\n")).ok, true);

  const balA = await sA.balance("acct:assets:bank");
  const balB = await sB.balance("acct:assets:bank");
  assert.equal(balA.data[1][0].aquantity.floatingPoint, 300);
  assert.equal(balB.data[1][0].aquantity.floatingPoint, 999);

  await sA.dispose();
  await sB.dispose();
});

test("Dynamic setTimeZone updates WASM clock at runtime and posixTimeZoneRule returns valid POSIX TZ", async () => {
  const s = await HledgerSession.init({ isolated: true });

  const tzRule = posixTimeZoneRule();
  assert.equal(typeof tzRule, "string");
  assert.ok(tzRule.length > 0);

  const r1 = await s.setTimeZone("UTC-5:30");
  assert.equal(r1.ok, true, r1.error);
  assert.equal(r1.clock.utcOffsetMinutes, 330);

  const r2 = await s.setTimeZone("UTC+4:00");
  assert.equal(r2.ok, true, r2.error);
  assert.equal(r2.clock.utcOffsetMinutes, -240);

  // Restore local timezone
  await s.setTimeZone(posixTimeZone());
  await s.dispose();
});

test("memoryStats reports WASM linear memory and active handle count accurately, and dispose() during load does not leak", async () => {
  const s = await HledgerSession.init({ isolated: true });
  const beforeStats = await s.memoryStats();
  assert.equal(beforeStats.ok, true);
  assert.ok(beforeStats.wasmMemoryBytes > 0);
  assert.equal(beforeStats.activeHandles, 0);

  await s.loadJournal("2026-01-01 Test\n    a  $1\n    b\n");
  const loadedStats = await s.memoryStats();
  assert.equal(loadedStats.activeHandles, 1);
  assert.equal(loadedStats.isLoaded, true);

  // Race: call dispose() while a load is already in flight
  const inFlight = s.loadJournal("2026-01-02 InFlight\n    a  $2\n    b\n");
  await s.dispose();
  const inFlightRes = await inFlight;
  assert.equal(inFlightRes.ok, false);
  assert.match(inFlightRes.error, /superseded/);
  assert.equal(s.isLoaded, false);

  const afterStats = await s.memoryStats();
  assert.equal(afterStats.activeHandles, 0, "handle must be freed and never leaked");
});

test("HledgerWorkerSession mirrors HledgerSession over worker RPC, supports fs proxy, AbortSignal, and terminate()", async () => {
  // Wire an in-process Worker adapter directly to js/worker.js's handleMessage
  // (exercises the exact RPC protocol, queue serialization, fs proxy, AbortSignal, and terminate)
  const listeners = new Set();
  const prevSelf = globalThis.self;
  let terminated = false;
  let chain = Promise.resolve();

  const mockWorker = {
    addEventListener(type, fn) {
      if (type === "message") listeners.add(fn);
    },
    postMessage(data) {
      if (terminated) return;
      chain = chain.then(() => handleMessage(data));
    },
    terminate() {
      terminated = true;
      listeners.clear();
    },
  };

  globalThis.self = {
    postMessage(msg) {
      if (terminated) return;
      queueMicrotask(() => {
        for (const fn of listeners) fn({ data: msg });
      });
    },
  };

  try {
    const ws = await HledgerWorkerSession.init({ worker: mockWorker });
    await ws.fs.setFile("dir/inc.journal", "2026-01-01 Inc\n    assets:bank  $42\n    equity:open\n");
    assert.equal(await ws.fs.hasFile("dir/inc.journal"), true);

    const loaded = await ws.loadJournal("include dir/inc.journal\n");
    assert.equal(loaded.ok, true, loaded.error);
    assert.equal(ws.isLoaded, true);
    assert.equal(ws.format, "journal");

    const bal = await ws.balance("acct:assets:bank");
    assert.equal(bal.ok, true, bal.error);
    assert.equal(bal.data[1][0].aquantity.floatingPoint, 42);

    // AbortSignal cancels an already-aborted call immediately
    const ac = new AbortController();
    ac.abort("cancelled-by-test");
    await assert.rejects(() => ws.stats("", null, ac.signal), /cancelled-by-test|aborted/i);

    await ws.dispose();
    assert.equal(ws.isLoaded, false);
    ws.terminate();
    assert.equal(ws.terminated, true);
    await assert.rejects(() => ws.engineInfo(), /terminated/i);
  } finally {
    globalThis.self = prevSelf;
  }
});

test("BUG-31: loadWasiShim throws an actionable npm install error in Node.js instead of ERR_UNSUPPORTED_ESM_URL_SCHEME", async () => {
  const { execFileSync } = await import("node:child_process");
  const { mkdtempSync, rmSync } = await import("node:fs");
  const { tmpdir } = await import("node:os");
  const { join, resolve } = await import("node:path");
  const { pathToFileURL } = await import("node:url");

  const emptyDir = mkdtempSync(join(tmpdir(), "hledger-no-shim-"));
  const storageUrl = pathToFileURL(resolve(new URL("../js/storage.js", import.meta.url).pathname)).href;
  try {
    let stderr = "";
    try {
      execFileSync(
        process.execPath,
        ["--input-type=module", "-e", `import { loadWasiShim } from ${JSON.stringify(storageUrl)}; await loadWasiShim();`],
        { cwd: emptyDir, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }
      );
      assert.fail("expected loadWasiShim to throw when package is absent");
    } catch (err) {
      stderr = String(err.stderr ?? err.message);
    }
    assert.match(stderr, /npm install @bjorn3\/browser_wasi_shim/);
    assert.doesNotMatch(stderr, /ERR_UNSUPPORTED_ESM_URL_SCHEME/);
  } finally {
    rmSync(emptyDir, { recursive: true, force: true });
  }
});
