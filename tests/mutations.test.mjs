// Transaction mutations: single delete, atomic batch delete, included-file / forecast guards.
import test from "node:test";
import assert from "node:assert/strict";
import { loadEngine } from "./session.mjs";

const engine = await loadEngine();
const info = await engine.info();
const has = (f) => info.features?.includes(f);

const JOURNAL = `; header comment
account assets:bank  ; type: A
account equity:open  ; type: E
commodity INR 1000.00

2026-01-01 T0 first
    assets:bank  INR 1
    equity:open

; a comment between transactions
2026-01-02 T1 second
    assets:bank  INR 2
    equity:open

2026-01-03 T2 third
    assets:bank  INR 3
    equity:open
2026-01-04 T3 fourth, no blank line before it
    assets:bank  INR 4
    equity:open

2026-01-05 T4 fifth
    assets:bank  INR 5
    equity:open
; trailing comment
`;
const descs = async () => (await engine.txns()).data.map((t) => t.description);

/** The only batch strategy available on older builds: single deletes, highest original id first. */
async function sequentialDescending(text, ids) {
  await engine.load(text);
  let last = null;
  for (const id of [...ids].sort((a, b) => b - a)) {
    const r = await engine.del(id);
    assert.ok(r.ok, r.error);
    last = r.rawText;
  }
  return last;
}

test("single delete removes exactly one transaction and keeps comments, directives and blank lines", async () => {
  await engine.load(JOURNAL);
  const r = await engine.del(1);
  assert.ok(r.ok, r.error);
  assert.ok(r.rawText.includes("; header comment") && r.rawText.includes("commodity INR 1000.00"));
  assert.ok(r.rawText.includes("; a comment between transactions") && r.rawText.includes("; trailing comment"));
  assert.ok(!r.rawText.includes("T1 second"));
  assert.deepStrictEqual(await descs(), ["T0 first", "T2 third", "T3 fourth, no blank line before it", "T4 fifth"]);
});

test("deleting several transactions with their ORIGINAL ids in ascending order is the bug the batch API exists to avoid", async () => {
  await engine.load(JOURNAL);
  await engine.del(1);          // T1 gone; T2 is now id 1...
  await engine.del(3);          // ...so original id 3 (T3) is now T4 -> wrong transaction deleted
  assert.deepStrictEqual(await descs(), ["T0 first", "T2 third", "T3 fourth, no blank line before it"]);
});

test("batch delete == single deletes from the bottom up, byte for byte", async (t) => {
  if (!has("batch-delete")) return t.skip("build has no deleteTransactions");
  const expected = await sequentialDescending(JOURNAL, [1, 3]);
  await engine.load(JOURNAL);
  const r = await engine.delMany([1, 3]);
  assert.ok(r.ok, r.error);
  assert.equal(r.deleted, 2);
  assert.equal(r.rawText, expected);
  assert.deepStrictEqual(await descs(), ["T0 first", "T2 third", "T4 fifth"]);
  assert.ok(r.rawText.includes("; a comment between transactions") && r.rawText.includes("; trailing comment"));
});

test("batch delete is order-independent and ignores duplicate ids", async (t) => {
  if (!has("batch-delete")) return t.skip("build has no deleteTransactions");
  await engine.load(JOURNAL);
  const a = await engine.delMany([3, 0, 3, 1]);
  await engine.load(JOURNAL);
  const b = await engine.delMany([0, 1, 3]);
  assert.ok(a.ok && b.ok);
  assert.equal(a.rawText, b.rawText);
});

test("batch delete of everything leaves a valid (header-only) journal", async (t) => {
  if (!has("batch-delete")) return t.skip("build has no deleteTransactions");
  await engine.load(JOURNAL);
  const r = await engine.delMany([0, 1, 2, 3, 4]);
  assert.ok(r.ok, r.error);
  assert.deepStrictEqual(await descs(), []);
  assert.ok(r.rawText.includes("account assets:bank"));
});

test("FAILURE during a batch changes nothing: bad index -> error, loaded journal untouched, later ops still fine", async (t) => {
  if (!has("batch-delete")) return t.skip("build has no deleteTransactions");
  await engine.load(JOURNAL);
  const before = await descs();
  for (const bad of [[1, 99], [-1], [], [1.5]]) {
    const r = await engine.delMany(bad);
    assert.equal(r.ok, false, `expected failure for ${JSON.stringify(bad)}`);
    assert.deepStrictEqual(await descs(), before, `journal must be untouched after ${JSON.stringify(bad)}`);
  }
  const ok = await engine.delMany([4]);
  assert.ok(ok.ok, ok.error);
});

/* ------------------------------------------------ included files & forecast */
const INCLUDED = `2026-10-01 Inc A
    assets:bank  INR 100
    equity:open

2026-10-02 Inc B
    assets:bank  INR 200
    equity:open
`;
const MAIN = `account assets:bank  ; type: A
account equity:open  ; type: E
include inc.journal

2026-11-01 Main one
    expenses:food  INR 5
    assets:bank

2026-11-02 Main two
    expenses:food  INR 6
    assets:bank
`;

test("transactions from included files are flagged non-editable and name their source file", async (t) => {
  if (!has("transaction-source-info")) return t.skip("build doesn't report transaction sources");
  engine.setFile("inc.journal", INCLUDED);
  await engine.load(MAIN);
  const data = (await engine.txns()).data;
  assert.deepStrictEqual(data.map((x) => [x.description, x.editable, x.source]),
    [["Inc A", false, "inc.journal"], ["Inc B", false, "inc.journal"], ["Main one", true, "input"], ["Main two", true, "input"]]);
  assert.match(data[0].blockedReason, /included file/);
});

test("deleting / editing a transaction that lives in an included file is REFUSED and the root text is never touched", async (t) => {
  if (!has("mutation-source-guard")) return t.skip("build predates the guard (it silently corrupts the root file: see README)");
  engine.setFile("inc.journal", INCLUDED);
  await engine.load(MAIN);
  const del = await engine.del(1);
  assert.equal(del.ok, false);
  assert.match(del.error, /included file/);
  const upd = await engine.upd(1, "2026-10-02 renamed\n    assets:bank  INR 200\n    equity:open");
  assert.equal(upd.ok, false);
  assert.deepStrictEqual(await descs(), ["Inc A", "Inc B", "Main one", "Main two"]);
});

test("a batch containing ANY included-file transaction is refused as a whole; a root-only batch succeeds", async (t) => {
  if (!has("mutation-source-guard") || !has("batch-delete")) return t.skip("needs guard + batch delete");
  engine.setFile("inc.journal", INCLUDED);
  await engine.load(MAIN);
  const refused = await engine.delMany([1, 2]);
  assert.equal(refused.ok, false);
  assert.deepStrictEqual(await descs(), ["Inc A", "Inc B", "Main one", "Main two"]);
  const ok = await engine.delMany([2, 3]);
  assert.ok(ok.ok, ok.error);
  assert.ok(ok.rawText.includes("include inc.journal"));
  assert.ok(!ok.rawText.includes("Main one") && !ok.rawText.includes("Main two"));
  assert.deepStrictEqual(await descs(), ["Inc A", "Inc B"]);
});

test("forecast (periodic-rule) transactions are flagged and cannot be deleted", async (t) => {
  if (!has("mutation-source-guard")) return t.skip("build predates the guard");
  const text = `account assets:bank  ; type: A
account equity:open  ; type: E
2026-01-01 real
    assets:bank  INR 1
    equity:open

~ monthly from 2026-02-01
    assets:bank  INR 1
    equity:open
`;
  await engine.load(text, true);
  const data = (await engine.txns()).data;
  const generated = data.filter((x) => x.editable === false);
  assert.ok(generated.length > 0, "forecast run produced generated transactions");
  assert.match(generated[0].blockedReason, /forecast/);
  const r = await engine.del(data.indexOf(generated[0]));
  assert.equal(r.ok, false);
});

/* ---------------------------------------------------------------- large input */
test("large journal: delete 500 of 2000 transactions in one call", async (t) => {
  if (!has("batch-delete")) return t.skip("build has no deleteTransactions");
  const N = 2000;
  const header = "account assets:bank  ; type: A\naccount equity:open  ; type: E\n\n";
  const body = Array.from({ length: N }, (_, i) => {
    const d = new Date(Date.UTC(2020, 0, 1 + i)).toISOString().slice(0, 10);
    return `${d} txn-${i}\n    assets:bank  INR ${i + 1}\n    equity:open\n`;
  }).join("\n");
  await engine.load(header + body);
  let seed = 12345; const rnd = () => (seed = (seed * 1664525 + 1013904223) % 4294967296) / 4294967296;
  const pick = new Set(); while (pick.size < 500) pick.add(Math.floor(rnd() * N));
  const t0 = Date.now();
  const r = await engine.delMany([...pick]);
  const ms = Date.now() - t0;
  assert.ok(r.ok, r.error);
  const left = await descs();
  assert.equal(left.length, N - 500);
  assert.deepStrictEqual(left, Array.from({ length: N }, (_, i) => `txn-${i}`).filter((_, i) => !pick.has(i)));
  console.log(`      (batch delete of 500/${N} took ${ms} ms)`);
});

test("EOF without trailing newline: editing or deleting the last transaction does not corrupt the file", async () => {
  const noNl = "2026-01-01 first\n    assets:bank  INR 10\n    equity:open\n\n2026-01-02 last\n    assets:bank  INR 20\n    equity:open";
  await engine.load(noNl);
  const del = await engine.del(1);
  assert.ok(del.ok, del.error);
  assert.ok(!del.rawText.includes("last") && !del.rawText.includes("INR 20"));
  assert.ok(del.rawText.endsWith("\n"));
  assert.deepStrictEqual(await descs(), ["first"]);
});
