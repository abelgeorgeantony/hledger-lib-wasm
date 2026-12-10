// Comprehensive tests for Bridge v4 ReportOptions, multi-period reports, valuation/cost/gain,
// holdings/lots, ROI, missing hledger reports (aregister, stats, activity, descriptions, codes,
// notes, files, close, selective check, ad-hoc assert, enhanced prices/accounts/commodities/payees/tags),
// native charts/SVG, and export formats (csv, tsv, html, txt, ledger).
import test, { before, after } from "node:test";
import assert from "node:assert/strict";
import { HledgerSession } from "../js/hledger.js";
import { byCommodity, normalizeStatement } from "./session.mjs";

let session;

before(async () => {
  session = await HledgerSession.init();
});

after(async () => {
  if (session) await session.dispose();
});

const RICH_JOURNAL = `
commodity $1,000.00
commodity EUR 1,000.00
commodity 1,000. AAPL  ; lots:

account assets:bank       ; type: A
account assets:cash       ; type: C
account assets:brokerage  ; type: A
account assets:unused     ; type: A
account liabilities:card  ; type: L
account equity:open       ; type: E
account income:salary     ; type: R
account revenue:gains     ; type: G
account expenses:food     ; type: X
account expenses:rent     ; type: X

payee Declared Payee
tag project

P 2026-03-01 EUR $1.20
P 2026-01-01 EUR $1.10
P 2026-03-15 AAPL $160.00

2026-01-01 * (OPEN-1) Opening | initial capital ; project:core
    assets:bank             $5000.00
    assets:cash             $500.00
    equity:open            -$5500.00

2026-01-10 * Buy Apple lot 1
    assets:brokerage        10 AAPL @ $100.00
    assets:bank            -$1000.00

2026-01-15 ! Coffee Shop | espresso ; project:alpha, mood:good
    expenses:food           $5.00
    assets:cash

2026-02-01 * (PAY-2) Employer | Feb salary ; project:work
    assets:bank             $3000.00
    income:salary          -$3000.00

2026-02-05 * Landlord | Feb rent
    expenses:rent           $1200.00
    assets:bank

2026-02-10 * Buy Apple lot 2
    assets:brokerage        10 AAPL @ $120.00
    assets:bank            -$1200.00

2026-02-20 * Euro cash
    assets:cash             EUR 100.00 @ $1.15
    assets:bank            -$115.00

2026-03-01 * Landlord | Mar rent
    expenses:rent           $1200.00
    assets:bank

2026-03-10 * Sell 15 AAPL
    assets:brokerage       -15 AAPL @ $150.00
    assets:bank             $2250.00

2026-03-15 * Grocery | dinner ; project:beta
    expenses:food           $45.00
    liabilities:card       -$45.00
`;

test("engineInfo reports bridgeVersion 4 and all v4 feature flags", async () => {
  const info = await session.engineInfo();
  assert.equal(info.ok, true);
  assert.equal(info.bridgeVersion, 4);
  assert.equal(info.hledgerLib, "2.0");
  for (const feat of [
    "report-options",
    "multi-period-reports",
    "balancesheetequity",
    "valuation-and-cost",
    "holdings-and-lots",
    "roi",
    "aregister",
    "stats",
    "activity",
    "close",
    "selective-check",
    "adhoc-assert",
    "charts-and-svg",
    "output-formats",
    "rich-transaction-json",
    "directives-api",
    "time-inspect",
    "multi-file-mutations",
    "preview-transaction",
    "format-transaction",
    "rich-input-opts",
    "csv-text-and-preview",
    "warnings-channel",
    "dynamic-timezone",
    "engine-stats",
  ]) {
    assert.ok(info.features.includes(feat), `missing feature ${feat}`);
  }
});

test("ReportOptions: tree vs flat, depth, drop, invert, statuses, pivot", async () => {
  assert.equal((await session.loadJournal(RICH_JOURNAL)).ok, true);

  // Tree mode includes parent "expenses" summing food ($50) + rent ($2400) = $2450
  const treeBal = await session.balance("acct:expenses", { accountListMode: "tree" });
  assert.equal(treeBal.ok, true, treeBal.error);
  const treeMap = Object.fromEntries(treeBal.data[0].map((r) => [r[0], byCommodity(r[3])]));
  assert.deepStrictEqual(treeMap["expenses"], { $: 2450 });
  assert.deepStrictEqual(treeMap["expenses:rent"], { $: 2400 });

  // Depth 1 clips to top-level accounts
  const d1 = await session.balance("acct:expenses", { depth: 1 });
  assert.equal(d1.ok, true, d1.error);
  assert.deepStrictEqual(d1.data[0].map((r) => r[0]), ["expenses"]);

  // Drop 1 removes "expenses:" prefix
  const dropped = await session.balance("acct:expenses", { drop: 1 });
  assert.equal(dropped.ok, true, dropped.error);
  assert.deepStrictEqual(dropped.data[0].map((r) => r[1]).sort(), ["food", "rent"]);

  // Invert flips signs
  const inv = await session.balance("acct:expenses:food", { invert: true });
  assert.equal(inv.ok, true, inv.error);
  assert.deepStrictEqual(byCommodity(inv.data[1]), { $: -50 });

  // Status filter: only Pending ("!") picks up the $5 coffee
  const pend = await session.balance("acct:expenses", { statuses: ["Pending"] });
  assert.equal(pend.ok, true, pend.error);
  assert.deepStrictEqual(byCommodity(pend.data[1]), { $: 5 });

  // Pivot by tag "project" (with empty:true because balanced txns with txn-level tags net to 0)
  const piv = await session.balance("", { pivot: "project", empty: true });
  assert.equal(piv.ok, true, piv.error);
  const pivAccts = piv.data[0].map((r) => r[0]);
  assert.ok(pivAccts.includes("alpha"), `expected pivoted alpha in ${JSON.stringify(pivAccts)}`);
  assert.ok(pivAccts.includes("beta"), `expected pivoted beta in ${JSON.stringify(pivAccts)}`);
});

test("Multi-period reports: multibalance, balance with interval, periodic statements, and balancesheetequity", async () => {
  assert.equal((await session.loadJournal(RICH_JOURNAL)).ok, true);

  // Multi-period balance by month with row totals and averages
  const mb = await session.multiBalance("acct:expenses", {
    interval: "monthly",
    rowTotal: true,
    average: true,
    period: "from 2026-01 to 2026-04",
  });
  assert.equal(mb.ok, true, mb.error);
  assert.equal(mb.data.prDates.length, 3, "Jan, Feb, Mar columns");
  assert.deepStrictEqual(byCommodity(mb.data.prTotals.prrTotal), { $: 2450 });

  // balance() with custom interval object switches to MultiBalanceReport
  const balMonthly = await session.balance("acct:expenses", { interval: { unit: "month", count: 1 } });
  assert.equal(balMonthly.ok, true, balMonthly.error);
  assert.ok(Array.isArray(balMonthly.data.prDates), "balance with interval returns PeriodicReport");

  // Periodic Income Statement
  const isMonthly = await session.incomestatement("", { interval: "monthly" });
  assert.equal(isMonthly.ok, true, isMonthly.error);
  assert.equal(isMonthly.data.cbrDates.length, 3);

  // Balance Sheet with Equity (balancesheetequity)
  const bse = await session.balancesheetequity("date:..2026-04-01");
  assert.equal(bse.ok, true, bse.error);
  const bseTitles = bse.data.cbrSubreports.map((s) => s[0]);
  assert.deepStrictEqual(bseTitles, ["Assets", "Liabilities", "Equity"]);
});

test("Valuation (-V / -X), Cost (-B), Holdings/Lots, and ROI", async () => {
  assert.equal((await session.loadJournal(RICH_JOURNAL)).ok, true);

  // Cost basis (-B): 5 remaining AAPL from lot 2 @ $120 = $600
  const costBal = await session.balance("acct:assets:brokerage", { cost: "toCost" });
  assert.equal(costBal.ok, true, costBal.error);
  assert.deepStrictEqual(byCommodity(costBal.data[1]), { $: 600 });

  // Market value (-V / -X $): 5 AAPL * $160 = $800
  const valBal = await session.balance("acct:assets:brokerage", {
    value: { type: "end", currency: "$" },
  });
  assert.equal(valBal.ok, true, valBal.error);
  assert.deepStrictEqual(byCommodity(valBal.data[1]), { $: 800 });

  // Holdings & lots report
  const hold = await session.holdings("", { today: "2026-03-20", valueCurrency: "$" });
  assert.equal(hold.ok, true, hold.error);
  const aaplRow = hold.data.rows.find((r) => r.commodity === "AAPL");
  assert.ok(aaplRow, "AAPL holding row exists");
  assert.equal(aaplRow.units.aquantity.floatingPoint, 5);
  assert.deepStrictEqual(byCommodity(aaplRow.costBasis), { $: 600 });
  assert.deepStrictEqual(byCommodity(aaplRow.marketValue), { $: 800 });
  assert.deepStrictEqual(byCommodity(aaplRow.unrealisedGain), { $: 200 });
  assert.deepStrictEqual(byCommodity(aaplRow.realisedGain), { $: 650 });

  const lotsRes = await session.lots("", { today: "2026-03-20", valueCurrency: "$" });
  assert.equal(lotsRes.ok, true, lotsRes.error);
  assert.equal(lotsRes.data.lots, true);
  assert.ok(lotsRes.data.rows.length > 0);

  // ROI (IRR & TWR) on brokerage investments
  const roiRes = await session.roi("", {
    investment: "acct:assets:brokerage",
    pnl: "acct:revenue:gains",
    value: { type: "end", currency: "$" },
    today: "2026-03-20",
  });
  assert.equal(roiRes.ok, true, roiRes.error);
  assert.equal(typeof roiRes.data.irrPct, "number", `expected numeric IRR, got ${JSON.stringify(roiRes.data)}`);
  assert.ok(roiRes.data.irrPct > 0, "profitable AAPL investment has positive IRR");
  assert.equal(typeof roiRes.data.twrTotalPct, "number");
});

test("New reports: aregister, stats, activity, descriptions, codes, notes, files, close", async () => {
  assert.equal((await session.loadJournal(RICH_JOURNAL)).ok, true);

  // aregister
  const areg = await session.aregister("assets:cash");
  assert.equal(areg.ok, true, areg.error);
  assert.equal(areg.data.account, "assets:cash");
  assert.equal(areg.data.items.length, 3);
  assert.ok(areg.data.items[1].otherAccounts.includes("expenses:food"));

  // stats
  const st = await session.stats("", { today: "2026-03-20" });
  assert.equal(st.ok, true, st.error);
  assert.equal(st.data.transactionCount, 10);
  assert.equal(st.data.startDate, "2026-01-01");
  assert.equal(st.data.endDate, "2026-03-15");
  assert.equal(st.data.marketPriceCount, 3);

  // activity
  const act = await session.activity("", { interval: "monthly" });
  assert.equal(act.ok, true, act.error);
  assert.equal(act.data.mode, "transactions");
  assert.equal(act.data.periods.length, 3);
  assert.equal(act.data.periods.reduce((s, p) => s + p.count, 0), 10);

  // descriptions, codes, notes, files
  const descs = await session.descriptions();
  assert.equal(descs.ok, true);
  assert.ok(descs.data.includes("Coffee Shop | espresso"));

  const codes = await session.codes();
  assert.equal(codes.ok, true);
  assert.deepStrictEqual(codes.data, ["OPEN-1", "PAY-2"]);

  const notes = await session.notes();
  assert.equal(notes.ok, true);
  assert.ok(notes.data.includes("espresso"));
  assert.ok(notes.data.includes("Feb rent"));

  const files = await session.files();
  assert.equal(files.ok, true);
  assert.equal(files.data.files.length, 1);
  assert.equal(files.data.files[0].path, "input");

  // close (clopen, assert, retain)
  const cl = await session.close("acct:assets|liabilities", { closeMode: "clopen", period: "to 2026-04-01" });
  assert.equal(cl.ok, true, cl.error);
  assert.equal(cl.data.transactions.length, 2);
  assert.match(cl.data.text, /closing balances/);
  assert.match(cl.data.text, /opening balances/);

  const clAssert = await session.close("acct:assets:bank", { closeMode: "assert", period: "to 2026-04-01" });
  assert.equal(clAssert.ok, true, clAssert.error);
  assert.match(clAssert.data.text, /=/);
});

test("Selective check, lots check, ad-hoc assert, and enhanced prices/accounts/commodities/payees/tags", async () => {
  assert.equal((await session.loadJournal(RICH_JOURNAL)).ok, true);

  // Selective check via options.checks and via query words
  const chkSel = await session.check("", { checks: ["accounts", "commodities", "lots"] });
  assert.equal(chkSel.ok, true, chkSel.error);
  assert.deepStrictEqual(chkSel.data.map((c) => c.name), ["accounts", "commodities", "lots"]);
  assert.equal(chkSel.data.every((c) => c.valid), true);

  // Ad-hoc assert (one passing, one failing)
  const chkAdhoc = await session.check("", {
    checks: ["balanceassertions"],
    asserts: [
      "none  acct:assets:bank balance:<0",
      "none  acct:expenses:rent balance:>1000",
    ],
  });
  assert.equal(chkAdhoc.ok, true, chkAdhoc.error);
  assert.equal(chkAdhoc.data.length, 3);
  assert.equal(chkAdhoc.data[1].valid, true);
  assert.equal(chkAdhoc.data[2].valid, false);

  // Enhanced prices: sorted chronologically, styled, inferMarketPrices, showReverse, summary
  const pr = await session.prices("");
  assert.equal(pr.ok, true, pr.error);
  assert.deepStrictEqual(pr.data.map((p) => p.pddate), ["2026-01-01", "2026-03-01", "2026-03-15"]);
  assert.equal(pr.data[0].pdamount.astyle.asprecision, 2);

  const prInf = await session.prices("", { inferMarketPrices: true, showReverse: true });
  assert.equal(prInf.ok, true, prInf.error);
  assert.ok(prInf.data.length > pr.data.length, "inferred + reverse prices expand list");

  const prSum = await session.prices("", { summary: true });
  assert.equal(prSum.ok, true, prSum.error);
  const eurSum = prSum.data.find((s) => s.commodity === "EUR");
  assert.equal(eurSum.count, 2);

  // Enhanced accounts: depth:1 works (BUG-04 fix), declarables unused/used
  const acctD1 = await session.accounts("depth:1");
  assert.equal(acctD1.ok, true, acctD1.error);
  assert.ok(acctD1.data.includes("assets") && acctD1.data.includes("expenses"));
  assert.ok(!acctD1.data.some((a) => a.includes(":")));

  const acctUnused = await session.accounts("", { declarables: "unused" });
  assert.equal(acctUnused.ok, true, acctUnused.error);
  assert.ok(acctUnused.data.includes("assets:unused"), `expected assets:unused in ${JSON.stringify(acctUnused.data)}`);
  assert.ok(!acctUnused.data.includes("assets:bank"));

  // Enhanced commodities: cur:EUR matches EUR without leaking P-directive commodities (BUG-05 fix)
  const commEur = await session.commodities("cur:EUR");
  assert.equal(commEur.ok, true, commEur.error);
  assert.deepStrictEqual(commEur.data, ["EUR"]);

  // Enhanced payees: declared payees included and unused works (BUG-12 fix)
  const payUnused = await session.payees("", { declarables: "unused" });
  assert.equal(payUnused.ok, true, payUnused.error);
  assert.deepStrictEqual(payUnused.data, ["Declared Payee"]);

  // Enhanced tags: query tag:project doesn't leak mood, and values:true returns tag values!
  const tagQ = await session.tags("tag:project");
  assert.equal(tagQ.ok, true, tagQ.error);
  assert.deepStrictEqual(tagQ.data, ["project"]);

  const tagVals = await session.tags("", { values: true });
  assert.equal(tagVals.ok, true, tagVals.error);
  assert.deepStrictEqual(tagVals.data.project, ["alpha", "beta", "core", "work"]);
});

test("Native charts/SVG and output formats (csv, tsv, html, txt, ledger) + printtext single blank line", async () => {
  assert.equal((await session.loadJournal(RICH_JOURNAL)).ok, true);

  // Native chart + SVG + chart CSV
  const ch = await session.chart("balance", "acct:expenses", { svg: { dark: false, width: 640 } });
  assert.equal(ch.ok, true, ch.error);
  assert.ok(ch.data.chart && Array.isArray(ch.data.chart.chPanels));
  assert.match(ch.data.svg, /<svg\b/);
  assert.ok(ch.data.csv.length > 0);

  const isSvg = await session.incomestatement("", { interval: "monthly", format: "svg" });
  assert.equal(isSvg.ok, true, isSvg.error);
  assert.match(isSvg.data.svg, /<svg\b/);

  // Export formats on balance
  for (const fmt of ["csv", "tsv", "html", "txt"]) {
    const res = await session.balance("acct:expenses", { format: fmt });
    assert.equal(res.ok, true, `${fmt}: ${res.error}`);
    assert.equal(typeof res.data, "string");
    assert.ok(res.data.includes("expenses:food"));
  }
  const htmlRes = await session.balance("acct:expenses", { format: "html" });
  assert.match(htmlRes.data, /<table\b/);

  // Ledger lot syntax output
  const led = await session.print("", { format: "ledger" });
  assert.equal(led.ok, true, led.error);
  assert.equal(typeof led.data, "string");
  assert.match(led.data, /AAPL/);

  // printText has single blank line between transactions, never triple newline (BUG-10 fix)
  const pt = await session.printText("");
  assert.equal(pt.ok, true, pt.error);
  assert.ok(!pt.data.includes("\n\n\n"), "printText must not insert double blank lines");
});

test("Budget report: styled amounts, half-open date spans, and safe error on unbalanced periodic rules", async () => {
  const j = `commodity $1,000.00
~ monthly
    expenses:food  $300
    assets:bank

2026-11-02 lunch
    expenses:food  $50
    assets:bank
`;
  assert.equal((await session.loadJournal(j)).ok, true);
  const b1 = await session.budget("date:2026-11-01..2026-12-01");
  assert.equal(b1.ok, true, b1.error);
  // Check commodity styling was applied (BUG-09 fix)
  const foodRow = b1.data.prRows.find((r) => r.prrName === "expenses:food");
  assert.ok(foodRow);
  assert.equal(foodRow.prrAmounts[0][0][0].astyle.asprecision, 2);

  // Half-open date span returns rows instead of empty (BUG-09 fix)
  const b2 = await session.budget("date:2026-03-01..");
  assert.equal(b2.ok, true, b2.error);
  assert.ok(b2.data.prRows.length > 0, "half-open date query must produce budget rows");

  // Unbalanced periodic rule returns clean { ok: false, error } instead of crashing WASM (BUG-03 fix)
  const badBudget = `~ monthly
    expenses:food  $300
    assets:bank  =$1000

2026-11-02 lunch
    expenses:food  $50
    assets:bank
`;
  assert.equal((await session.loadJournal(badBudget)).ok, true);
  const bErr = await session.budget("date:2026-11-01..2026-12-01");
  assert.equal(bErr.ok, false);
  assert.equal(typeof bErr.error, "string");
  // Engine remains completely healthy afterwards
  const balAfter = await session.balance("");
  assert.equal(balAfter.ok, true);
});

test("BUG-28: ROI honors options.interval and never emits spurious empty-commodity zero amounts", async () => {
  const invJournal = `commodity $1,000.00
commodity 1,000. AAPL  ; lots:

account assets:bank      ; type: A
account assets:inv       ; type: A
account equity:open      ; type: E
account revenue:gains    ; type: G

P 2026-01-31 AAPL $110.00
P 2026-02-28 AAPL $120.00
P 2026-03-15 AAPL $130.00

2026-01-01 Opening
    assets:bank     $5000.00
    equity:open    -$5000.00

2026-01-05 Buy AAPL
    assets:inv      10 AAPL @ $100.00
    assets:bank    -$1000.00

2026-02-10 Buy more AAPL
    assets:inv      5 AAPL @ $115.00
    assets:bank    -$575.00
`;
  assert.equal((await session.loadJournal(invJournal)).ok, true);

  const roiMonthly = await session.roi("", {
    investment: "acct:assets:inv",
    interval: "monthly",
    value: { type: "end", currency: "$" },
    today: "2026-03-15",
  });
  assert.equal(roiMonthly.ok, true, roiMonthly.error);
  assert.ok(Array.isArray(roiMonthly.data.periods), "roi returns periods array");
  assert.equal(roiMonthly.data.periods.length, 3, "Jan, Feb, Mar periods");
  assert.equal(roiMonthly.data.periods[0].begin, "2026-01-01");
  assert.equal(roiMonthly.data.periods[0].end, "2026-01-31");
  assert.equal(roiMonthly.data.periods[1].begin, "2026-02-01");
  assert.equal(roiMonthly.data.periods[2].begin, "2026-03-01");

  // No spurious empty-commodity "" zero entries in cashflow or cashflows
  const assertNoEmptyComm = (arr, label) => {
    for (const a of arr) {
      assert.notEqual(a.acommodity, "", `spurious empty commodity in ${label}: ${JSON.stringify(arr)}`);
    }
  };
  assertNoEmptyComm(roiMonthly.data.cashflow, "total cashflow");
  for (const cf of roiMonthly.data.cashflows) {
    assertNoEmptyComm(cf.amount, "total cashflows item");
  }
  for (const p of roiMonthly.data.periods) {
    assertNoEmptyComm(p.cashflow, `period ${p.begin} cashflow`);
    for (const cf of p.cashflows) {
      assertNoEmptyComm(cf.amount, `period ${p.begin} cashflows item`);
    }
  }
  assert.deepStrictEqual(byCommodity(roiMonthly.data.cashflow), { $: -1575 });

  // Non-JSON tabular format works on ROI too
  const roiCsv = await session.roi("", {
    investment: "acct:assets:inv",
    interval: "monthly",
    value: { type: "end", currency: "$" },
    today: "2026-03-15",
    format: "csv",
  });
  assert.equal(roiCsv.ok, true, roiCsv.error);
  assert.match(roiCsv.data, /2026-01-01/);
  assert.match(roiCsv.data, /2026-02-01/);
});

test("BUG-29: holdings and lots attribute realized gains per (account, commodity) without leaking across sibling holdings", async () => {
  const multiComm = `commodity $1,000.00
commodity 1,000. AAPL  ; lots:
commodity 1,000. MSFT  ; lots:

account assets:bank       ; type: A
account assets:brokerage  ; type: A
account equity:open       ; type: E
account revenue:gains     ; type: G

P 2026-03-15 AAPL $160.00
P 2026-03-15 MSFT $210.00

2026-01-01 Opening
    assets:bank       $5000.00
    equity:open      -$5000.00

2026-01-10 Buy AAPL and MSFT
    assets:brokerage   10 AAPL @ $100.00
    assets:brokerage    5 MSFT @ $200.00
    assets:bank       -$2000.00

2026-02-15 Sell 5 AAPL only
    assets:brokerage   -5 AAPL @ $150.00
    assets:bank        $750.00
`;
  assert.equal((await session.loadJournal(multiComm)).ok, true);

  const hold = await session.holdings("", { today: "2026-03-15", valueCurrency: "$" });
  assert.equal(hold.ok, true, hold.error);
  const aapl = hold.data.rows.find((r) => r.commodity === "AAPL");
  const msft = hold.data.rows.find((r) => r.commodity === "MSFT");
  assert.ok(aapl && msft, "both AAPL and MSFT rows exist");
  assert.deepStrictEqual(byCommodity(aapl.realisedGain), { $: 250 });
  assert.deepStrictEqual(byCommodity(msft.realisedGain), {});
  assert.deepStrictEqual(byCommodity(hold.data.totals.realisedGain), { $: 250 });

  // Also verify per-lot view
  const lots = await session.lots("", { today: "2026-03-15", valueCurrency: "$" });
  assert.equal(lots.ok, true, lots.error);
  const msftLot = lots.data.rows.find((r) => r.commodity === "MSFT");
  const aaplLot = lots.data.rows.find((r) => r.commodity === "AAPL");
  assert.deepStrictEqual(byCommodity(aaplLot.realisedGain), { $: 250 });
  assert.deepStrictEqual(byCommodity(msftLot.realisedGain), {});
});
