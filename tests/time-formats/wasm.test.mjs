// The REAL built engine, driven through the real js/hledger.js.
//
// Needs the build output (run ./build.sh first) and the WASI shim:
//     cd tests/time-formats && npm install @bjorn3/browser_wasi_shim@0.4.2
//     node --test tests/time-formats/wasm.test.mjs
// Skipped, with the reason, when either is missing. The pure-Haskell semantics are covered by native/;
// this file is what proves the compiled module exports the new API and keeps time as the page does.
import test from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { register } from "node:module";
import { fileURLToPath } from "node:url";
import { dirname, resolve } from "node:path";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
const shimPath = [
  resolve(root, "tests/time-formats/node_modules/@bjorn3/browser_wasi_shim/dist/index.js"),
  resolve(root, "tests/node_modules/@bjorn3/browser_wasi_shim/dist/index.js"),
].find((p) => existsSync(p)) ?? resolve(root, "tests/node_modules/@bjorn3/browser_wasi_shim/dist/index.js");
const need = {
  "wasm/hledger-wasm-final.js": resolve(root, "wasm/hledger-wasm-final.js"),
  "wasm/hledger-wasm-final.wasm.gz": resolve(root, "wasm/hledger-wasm-final.wasm.gz"),
  "@bjorn3/browser_wasi_shim": shimPath,
};
const missing = Object.entries(need).filter(([, p]) => !existsSync(p)).map(([n]) => n);

if (missing.length) {
  test("real WASM engine", { skip: `missing: ${missing.join(", ")}` }, () => {});
} else {
  register("./wasm-hooks.mjs", import.meta.url);
  globalThis.window = { location: { protocol: "file:", hostname: "" } };
  globalThis.fetch = async (url) => ({ body: new Response(readFileSync(need["wasm/hledger-wasm-final.wasm.gz"])).body });
  const { HledgerSession, formatSupport } = await import("../../js/hledger.js");

  const hours = (amounts) => amounts.map((a) => [a.acommodity, a.aquantity.decimalMantissa / 10 ** a.aquantity.decimalPlaces]);
  const balance = (r) => Object.fromEntries(r.data[0].map((row) => [row[0], hours(row[3])[0][1]]));

  test("engineInfo advertises the time formats", async () => {
    const s = await HledgerSession.init();
    const info = await s.engineInfo();
    assert.equal(info.hledgerLib, "2.0");
    assert.ok(info.bridgeVersion >= 3);
    assert.deepEqual(info.formats, ["journal", "timeclock", "timedot"]);
    for (const f of ["timeclock", "timedot", "journal"]) assert.deepEqual(formatSupport(info, f), { supported: true, missing: [] });
  });

  test("the engine's clock uses the page's UTC offset (TZ reaches the WASM libc)", async () => {
    const s = await HledgerSession.init();
    const info = await s.engineInfo();
    assert.equal(info.clock.utcOffsetMinutes, -new Date().getTimezoneOffset(),
      "if this fails, running timeclock sessions are closed at UTC instead of local time: Wedger shows a warning for it");
  });

  test("timeclock: pairs, midnight split, reports", async () => {
    const s = await HledgerSession.init();
    const r = await s.loadTimeclock("i 2026/11/02 22:21:45 a\no 2026/11/03 02:00:34\ni 2026/11/04 09:00:00 b\no 2026/11/04 10:30:00\n");
    assert.equal(r.ok, true);
    assert.equal(s.format, "timeclock");
    const bal = await s.balance("");
    const got = balance(bal);
    assert.ok(Math.abs(got.a - 13129 / 3600) < 1e-9, `expected exact 13129/3600h, got ${got.a}`);
    assert.equal(got.b, 1.5);
    assert.equal(bal.data[0][0][3][0].astyle.asprecision, 2);
    assert.deepEqual(hours((await s.balance("acct:b")).data[1]), [["h", 1.5]]);
    await s.dispose();
  });

  test("timeclock: a running session is closed at the engine clock", async () => {
    const s = await HledgerSession.init();
    const now = new Date();
    const p = (n) => String(n).padStart(2, "0");
    const day = `${now.getFullYear()}/${p(now.getMonth() + 1)}/${p(now.getDate())}`;
    const r = await s.loadTimeclock(`i ${day} 00:00:00 running\n`);
    assert.equal(r.ok, true);
    assert.ok(r.asOf, "the load reports the clock it closed sessions at");
    const expected = (now.getHours() * 3600 + now.getMinutes() * 60 + now.getSeconds()) / 3600;
    assert.ok(Math.abs(balance(await s.balance(""))["running"] - expected) < 0.05);
    await s.dispose();
  });

  test("timedot: dots, units, letters and tags", async () => {
    const s = await HledgerSession.init();
    assert.equal((await s.loadTimedot("2026-11-02\nwork  .... ..\nhome  20m\nx  AAB\n")).ok, true);
    const tdBal = await s.balance("");
    const tdGot = balance(tdBal);
    assert.ok(Math.abs(tdGot.home - 20 / 60) < 1e-9, `expected exact 20/60h, got ${tdGot.home}`);
    assert.equal(tdGot.work, 1.5);
    assert.equal(tdGot.x, 0.75);
    assert.equal(tdBal.data[0][0][3][0].astyle.asprecision, 2);
    const tags = await s.tags("");
    assert.deepEqual(tags.data, ["t"]);
    const regB = await s.register("tag:t=B");
    assert.equal(regB.data.length, 1);
    await s.dispose();
  });

  test("time handles refuse journal edits; invalid input is an error, not a crash", async () => {
    const s = await HledgerSession.init();
    await s.loadTimedot("2026-11-02\na  ..\n");
    assert.equal((await s.deleteTransaction(0)).ok, false);
    const bad = await s.loadTimeclock("o 2026/11/02 10:00:00\n");
    assert.equal(bad.ok, false);
    assert.match(bad.error, /clockin/i);
    assert.equal((await s.loadJournal("2026-01-01 x\n    a  1\n    b\n")).ok, true, "the engine still works afterwards");
    await s.dispose();
  });
}
