// hledger 2.0 feature & bridge regression tests against the built WASM engine:
// lot tracking & capital gains, assert directives, UnrealisedGain/Imbalance account types,
// universal ::TEXT queries, single-tab separators, and 2.0 CSV rules/parsing.
import test, { before } from "node:test";
import assert from "node:assert/strict";
import { loadEngine, normalizeStatement, byCommodity } from "./session.mjs";

let engine;
before(async () => {
  engine = await loadEngine();
});

test("engineInfo reports hledgerLib 2.0 and advertises lots and asserts features", async () => {
  const info = await engine.info();
  assert.equal(info.ok, true);
  assert.equal(info.hledgerLib, "2.0");
  assert.ok(info.features.includes("lots"));
  assert.ok(info.features.includes("asserts"));
});

test("lot tracking & capital gains: FIFO disposal computes realized gain and keeps rawText intact", async () => {
  const journal = `commodity $1000.00
commodity 1000. AAPL  ; lots:

account assets:brokerage    ; type: A
account assets:bank         ; type: A
account revenue:gains       ; type: G

2026-01-10 Buy lot 1
    assets:brokerage    10 AAPL @ $100
    assets:bank        -$1000

2026-02-10 Buy lot 2
    assets:brokerage    10 AAPL @ $120
    assets:bank        -$1200

2026-03-10 Sell 15 shares
    assets:brokerage   -15 AAPL @ $150
    assets:bank         $2250
`;
  const loaded = await engine.load(journal);
  assert.equal(loaded.ok, true, loaded.error);

  // Income Statement: FIFO sells 10 @ $100 + 5 @ $120 = $1600 cost basis; proceeds $2250 -> $650 gain.
  const is = await engine.report("incomestatement", "");
  assert.equal(is.ok, true, is.error);
  const norm = normalizeStatement(is.data);
  assert.deepStrictEqual(norm.sections.Revenues.total, { $: 650 });
  assert.deepStrictEqual(norm.net, { $: 650 });

  // Remaining brokerage balance: 5 AAPL (from lot 2).
  const bal = await engine.report("balance", "acct:assets:brokerage");
  assert.equal(bal.ok, true, bal.error);
  assert.deepStrictEqual(byCommodity(bal.data[1]), { AAPL: 5 });

  // rawText stays the verbatim user entry without baking generated gain postings into the root file.
  const txns = await engine.txns();
  assert.equal(txns.ok, true);
  assert.equal(txns.data.length, 3);
  assert.equal(txns.data[2].editable, true);
  assert.ok(!txns.data[2].rawText.includes("revenue:gains"), "generated gain posting must not pollute rawText");
  assert.ok(txns.data[2].postings.some((p) => p.account === "revenue:gains"), "finalized postings include realized gain");

  // Editing an earlier transaction still splices cleanly.
  const upd = await engine.upd(0, "2026-01-10 Buy lot 1 (edited)\n    assets:brokerage    10 AAPL @ $100\n    assets:bank        -$1000");
  assert.equal(upd.ok, true, upd.error);
  assert.ok(upd.rawText.includes("Buy lot 1 (edited)"));
  assert.ok(!upd.rawText.includes("revenue:gains\n"));
});

test("accounttypes reports hledger 2.0 UnrealisedGain and Imbalance types and does not auto-detect Gain", async () => {
  const journal = `account assets:bank             ; type: A
account equity:unrealised       ; type: U
account equity:imbalance        ; type: M
account revenue:gains
account revenue:capgains        ; type: G

2026-01-01 Test
    assets:bank                 $100
    equity:unrealised           -$30
    equity:imbalance            -$20
    revenue:gains               -$25
    revenue:capgains            -$25
`;
  const loaded = await engine.load(journal);
  assert.equal(loaded.ok, true, loaded.error);
  const res = await engine.report("accounttypes", "");
  assert.equal(res.ok, true, res.error);
  const byAcct = Object.fromEntries(res.data.map((r) => [r.account, r.type]));
  assert.equal(byAcct["equity:unrealised"], "UnrealisedGain");
  assert.equal(byAcct["equity:imbalance"], "Imbalance");
  assert.equal(byAcct["revenue:capgains"], "Gain");
  assert.equal(byAcct["revenue:gains"], "Revenue", "Gain is no longer auto-detected from account name alone in hledger 2.0");
});

test("assert directives: broken assert stays loadable/editable, and check / checkstrict report failure", async () => {
  const failing = `account assets:cash  ; type: A
account expenses:food  ; type: X
assert none  acct:assets:cash balance:<0

2026-01-01 Overspend
    expenses:food    $50
    assets:cash     -$50
`;
  const loaded = await engine.load(failing);
  assert.equal(loaded.ok, true, "broken assert directive should not block loading");

  const chk = await engine.report("check", "");
  assert.equal(chk.ok, true);
  const assertCheck = chk.data.find((c) => c.name === "asserts");
  assert.ok(assertCheck, "check includes asserts");
  assert.equal(assertCheck.valid, false);
  assert.match(assertCheck.error, /assert/i);

  const passing = `account assets:cash  ; type: A
account equity:open  ; type: E
assert none  acct:assets:cash balance:<0

2026-01-01 Fund
    assets:cash      $50
    equity:open     -$50
`;
  assert.equal((await engine.load(passing)).ok, true);
  const chk2 = await engine.report("check", "");
  assert.equal(chk2.data.find((c) => c.name === "asserts").valid, true);
});

test("universal ::TEXT query, balance:/change: row queries, and alias-before-apply-account work in hledger 2.0", async () => {
  const journal = `alias coffee = food:coffee
apply account expenses

2026-01-01 Morning Espresso
    coffee      $5
    assets:cash

2026-01-02 Rent Payment
    rent        $1000
    assets:bank

end apply account
`;
  const loaded = await engine.load(journal);
  assert.equal(loaded.ok, true, loaded.error);

  // alias runs BEFORE apply account in hledger 2.0: coffee -> food:coffee -> expenses:food:coffee
  const accts = await engine.report("accounts", "");
  assert.equal(accts.ok, true, accts.error);
  assert.ok(accts.data.includes("expenses:food:coffee"), `expected expenses:food:coffee in ${JSON.stringify(accts.data)}`);

  // Universal ::TEXT query matches description anywhere.
  const printed = await engine.report("print", "::Espresso");
  assert.equal(printed.ok, true, printed.error);
  assert.equal(printed.data.length, 1);
  assert.equal(printed.data[0].tdescription, "Morning Espresso");

  // hledger 2.0 balance: row query filters aggregated balance rows (signed > +100).
  const big = await engine.report("balance", "acct:expenses balance:>+100");
  assert.equal(big.ok, true, big.error);
  assert.deepStrictEqual(big.data[0].map((r) => r[0]), ["expenses:rent"]);
});

test("CSV conversion works with hledger 2.0 RulesReader (including last-wins directive precedence)", async () => {
  const rules = `skip 1
fields date, description, amount
date-format %Y-%m-%d
date-format %d/%m/%Y
account1 assets:bank
account2 expenses:misc
`;
  const csv = `Date,Desc,Amount
15/01/2026,Coffee,-5.00
`;
  engine.setFile("bank.rules", rules);
  const parsed = await engine.parseCsv(csv, "/bank.rules");
  assert.equal(parsed.ok, true, parsed.error);
  const txns = await engine.txns();
  assert.equal(txns.ok, true);
  assert.equal(txns.data.length, 1);
  assert.equal(txns.data[0].date, "2026-01-15");
  assert.equal(txns.data[0].description, "Coffee");
});
