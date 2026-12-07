// HledgerSession (js/hledger.js) against a scripted stand-in for the WASM exports.
// What this covers: the format is explicit and validated, it reaches the engine, a session never
// serves one format's parsed state for another, stale loads are freed, journal-only edits are refused
// for time files, and an outdated build is reported rather than papered over.
// (The REAL engine is covered by native/ and by wasm.test.mjs.)
//
//   node --test tests/time-formats/session.test.mjs
import test from "node:test";
import assert from "node:assert/strict";
import { register } from "node:module";
import { gzipSync } from "node:zlib";

register("./loader-hooks.mjs", import.meta.url);
globalThis.window = { location: { protocol: "file:", hostname: "" } };
globalThis.fetch = async () => ({ body: new Response(gzipSync(Buffer.from([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0]))).body });

/* ------------------------------------------------------ the scripted engine */
const calls = [];
const handles = new Map();                       // handle -> { format, text }
let nextHandle = 1;
let gate = null;                                 // when set, parseFile waits on it (to order overlapping loads)

const exports = {};
function installEngine({ withParseFile = true } = {}) {
  calls.length = 0; handles.clear(); nextHandle = 1; gate = null;
  for (const k of Object.keys(exports)) delete exports[k];
  const load = (format, text) => {
    if (text === "BAD") return JSON.stringify({ ok: false, error: "parse error" });
    const handle = nextHandle++;
    handles.set(handle, { format, text });
    return JSON.stringify({ ok: true, handle, format, ...(format === "timeclock" ? { asOf: "2026-11-27 15:45:12", utcOffsetMinutes: 330 } : {}) });
  };
  if (withParseFile) {
    exports.parseFile = async (format, text, options) => {
      calls.push(["parseFile", format, text, options]);
      if (gate) await gate;
      return load(format, text);
    };
  }
  exports.parseJournal = async (text, forecast) => { calls.push(["parseJournal", text, forecast]); return load("journal", text); };
  exports.parseCsv = async (csv, rules) => { calls.push(["parseCsv", csv, rules]); return load("journal", csv); };
  exports.freeJournal = async (h) => { calls.push(["freeJournal", h]); handles.delete(h); };
  exports.runReport = async (h, name, query) => {
    calls.push(["runReport", h, name, query]);
    const entry = handles.get(h);
    return JSON.stringify(entry ? { ok: true, data: { handle: h, format: entry.format, text: entry.text, name, query } } : { ok: false, error: "invalid handle" });
  };
  exports.balanceTransaction = async (h) => { calls.push(["balanceTransaction", h]); return JSON.stringify({ ok: true }); };
  exports.updateTransaction = async (h) => { calls.push(["updateTransaction", h]); return JSON.stringify({ ok: true }); };
  exports.deleteTransaction = async (h) => { calls.push(["deleteTransaction", h]); return JSON.stringify({ ok: true }); };
  exports.deleteTransactions = async (h) => { calls.push(["deleteTransactions", h]); return JSON.stringify({ ok: true }); };
  exports.getJournalJSON = async (h) => JSON.stringify({ ok: true, format: handles.get(h)?.format, data: [] });
}
installEngine();
WebAssembly.instantiate = async () => ({ instance: { exports } });

const { HledgerSession, INPUT_FORMATS, formatSupport } = await import("../../js/hledger.js");
const { posixTimeZone } = await import("../../js/storage.js");
const names = () => calls.map((c) => c[0]);

/* ------------------------------------------------------------------- tests */
test("the three formats are exported, frozen", () => {
  assert.deepEqual([...INPUT_FORMATS], ["journal", "timeclock", "timedot"]);
  assert.throws(() => { "use strict"; INPUT_FORMATS.push("csv"); });
});

test("loadFile validates the format before the engine is called", async () => {
  installEngine();
  const s = await HledgerSession.init();
  for (const bad of ["csv", "", undefined, null, "Journal", ".timeclock", "TIMEDOT"]) {
    const r = await s.loadFile("x", bad);
    assert.equal(r.ok, false, `format ${JSON.stringify(bad)} must be refused`);
    assert.match(r.error, /Unsupported file format/);
  }
  assert.deepEqual(calls, [], "the engine was never reached");
  assert.equal(s.isLoaded, false);
});

test("loadFile hands the named format and the options to parseFile", async () => {
  installEngine();
  const s = await HledgerSession.init();
  await s.loadFile("T", "timeclock", { forecast: true });
  await s.loadFile("D", "timedot");
  await s.loadFile("J", "journal", { forecast: true });
  const parse = calls.filter((c) => c[0] === "parseFile");
  assert.deepEqual(parse.map((c) => [c[1], c[2], JSON.parse(c[3])]), [
    ["timeclock", "T", { forecast: false }],     // forecast is journal-only: never forwarded for a time file
    ["timedot", "D", { forecast: false }],
    ["journal", "J", { forecast: true }],
  ]);
  await s.dispose();
});

test("loadTimeclock / loadTimedot are the explicit helpers", async () => {
  installEngine();
  const s = await HledgerSession.init();
  assert.equal((await s.loadTimeclock("a")).format, "timeclock");
  assert.equal(s.format, "timeclock");
  assert.equal((await s.loadTimedot("b")).format, "timedot");
  assert.equal(s.format, "timedot");
  await s.dispose();
  assert.equal(s.format, null);
});

test("loadJournal keeps using parseJournal (compatibility)", async () => {
  installEngine();
  const s = await HledgerSession.init();
  const r = await s.loadJournal("J", true);
  assert.equal(r.ok, true);
  assert.deepEqual(calls[0], ["parseJournal", "J", "1"]);
  assert.equal(s.format, "journal");
  await s.loadJournal("J2");
  assert.deepEqual(calls.find((c) => c[0] === "parseJournal" && c[1] === "J2"), ["parseJournal", "J2", ""]);
  await s.dispose();
});

test("identical text in two formats never shares parsed state", async () => {
  installEngine();
  const s = await HledgerSession.init();
  const same = "i 2026/11/02 09:00:00 a\no 2026/11/02 10:00:00\n";
  await s.loadFile(same, "timeclock");
  const a = await s.balance();
  await s.loadFile(same, "journal");
  const b = await s.balance();
  await s.loadFile(same, "timedot");
  const c = await s.balance();
  assert.deepEqual([a.data.format, b.data.format, c.data.format], ["timeclock", "journal", "timedot"]);
  assert.equal(new Set([a.data.handle, b.data.handle, c.data.handle]).size, 3, "three loads, three handles");
  assert.equal(handles.size, 1, "only the current handle is kept; the others were freed");
  assert.equal(calls.filter((c) => c[0] === "parseFile").length, 3, "each load re-parsed; nothing was served from a text cache");
  await s.dispose();
});

test("loadInfo carries the engine clock for timeclock loads only", async () => {
  installEngine();
  const s = await HledgerSession.init();
  await s.loadTimeclock("T");
  assert.deepEqual(s.loadInfo, { format: "timeclock", asOf: "2026-11-27 15:45:12", utcOffsetMinutes: 330 });
  await s.loadTimedot("D");
  assert.deepEqual(s.loadInfo, { format: "timedot" });
  await s.dispose();
  assert.equal(s.loadInfo, null);
});

test("a failed load reports the error and leaves nothing loaded (as loadJournal always did)", async () => {
  installEngine();
  const s = await HledgerSession.init();
  await s.loadTimedot("good");
  const r = await s.loadTimeclock("BAD");
  assert.equal(r.ok, false);
  assert.equal(r.error, "parse error");
  assert.equal(s.isLoaded, false, "the previous handle is released, so reports cannot answer for the wrong file");
  assert.equal(s.format, null);
  assert.equal(handles.size, 0, "nothing leaked");
  assert.equal((await s.balance()).ok, false);
  await s.dispose();
});

test("stale-load protection: the older, slower load is freed and loses", async () => {
  installEngine();
  const s = await HledgerSession.init();
  let release;
  gate = new Promise((r) => { release = r; });
  const older = s.loadFile("slow", "timeclock");        // waits on the gate
  await new Promise((r) => setImmediate(r));
  gate = null;
  const newer = await s.loadFile("fast", "timedot");    // finishes first
  assert.equal(newer.ok, true);
  release();
  const lost = await older;
  assert.equal(lost.ok, false);
  assert.match(lost.error, /superseded/);
  assert.equal(s.format, "timedot", "the newer load stays loaded");
  assert.equal(handles.size, 1, "the superseded handle was freed, not leaked");
  assert.equal((await s.balance()).data.text, "fast");
  await s.dispose();
});

test("journal transaction edits are refused for time files, without calling the engine", async () => {
  installEngine();
  const s = await HledgerSession.init();
  for (const load of ["timeclock", "timedot"]) {
    await s.loadFile("x", load);
    calls.length = 0;
    for (const r of [await s.balanceTransaction("t"), await s.updateTransaction(0, "t"), await s.deleteTransaction(0), await s.deleteTransactions([0])]) {
      assert.equal(r.ok, false);
      assert.match(r.error, new RegExp(`${load} file`));
    }
    assert.deepEqual(names().filter((n) => /Transaction/.test(n)), [], "no edit reached the engine");
  }
  await s.loadFile("x", "journal");
  assert.equal((await s.deleteTransaction(0)).ok, true, "journals can still be edited");
  await s.dispose();
});

test("parseCsv still loads a journal handle", async () => {
  installEngine();
  const s = await HledgerSession.init();
  s.fs.setFile("x", "y");
  assert.equal((await s.parseCsv("a,b", "rules")).ok, true);
  assert.equal(s.format, "journal");
  assert.equal((await s.deleteTransaction(0)).ok, true);
  await s.dispose();
});

test("an engine build without parseFile: time formats are reported unsupported, journals still load", async () => {
  installEngine({ withParseFile: false });
  const s = await HledgerSession.init();
  const t = await s.loadFile("x", "timeclock");
  assert.equal(t.ok, false);
  assert.equal(t.unsupported, true);
  assert.match(t.error, /can't read timeclock/);
  assert.equal(s.isLoaded, false, "nothing was loaded and nothing silently substituted");
  const j = await s.loadFile("2026-01-01 x\n", "journal");
  assert.equal(j.ok, true);
  assert.equal(calls.at(-1)[0], "parseJournal");
  await s.dispose();
  installEngine();
});

test("reports with nothing loaded fail clearly", async () => {
  installEngine();
  const s = await HledgerSession.init();
  const r = await s.balance();
  assert.equal(r.ok, false);
});

test("formatSupport reads engineInfo features", () => {
  const modern = { features: ["parse-file", "timeclock-reader", "timedot-reader"] };
  const half = { features: ["parse-file", "timeclock-reader"] };
  assert.deepEqual(formatSupport(modern, "timedot"), { supported: true, missing: [] });
  assert.deepEqual(formatSupport(half, "timedot"), { supported: false, missing: ["timedot-reader"] });
  assert.deepEqual(formatSupport({ features: [] }, "timeclock"), { supported: false, missing: ["parse-file", "timeclock-reader"] });
  assert.deepEqual(formatSupport({ features: [] }, "journal"), { supported: true, missing: [] });
  assert.equal(formatSupport(modern, "csv").supported, false);
  assert.equal(formatSupport(null, "timeclock").supported, false);
});

test("the WASI environment carries the browser's UTC offset as TZ", () => {
  assert.match((globalThis.__wasiEnv ?? []).join(" "), /^TZ=UTC/, "createWasiEnvironment passed a TZ");
  const at = (minutesWestOfUtc) => posixTimeZone({ getTimezoneOffset: () => minutesWestOfUtc });
  assert.equal(at(0), "UTC");
  assert.equal(at(-330), "UTC-5:30", "India is 5:30 EAST of UTC, which POSIX writes with a minus");
  assert.equal(at(-345), "UTC-5:45");
  assert.equal(at(300), "UTC+5:00", "US Eastern standard time is WEST of UTC");
  assert.equal(at(-60), "UTC-1:00");
  assert.equal(at(570), "UTC+9:30");
});
