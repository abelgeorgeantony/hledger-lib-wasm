// Statement reports must match the hledger CLI (bs / is / cf), not merely "look plausible".
// Expectations below are literal, hand-checked numbers; when a native `hledger` is on PATH
// each one is ALSO checked against the real CLI, so a wrong expectation can't hide a bug.
import test from "node:test";
import assert from "node:assert/strict";
import { loadEngine, normalizeStatement, byCommodity, cliAvailable, cliStatement } from "./session.mjs";

const engine = await loadEngine();
const info = await engine.info();
const CMD = { balancesheet: "bs", incomestatement: "is", cashflow: "cf" };

/* ---------------------------------------------------------------- fixtures */
const BASE = `
account assets:bank  ; type: A
account liabilities:loan  ; type: L
account equity:opening  ; type: E
account income:salary  ; type: R
account expenses:food  ; type: X

2026-10-01 Opening balance
    assets:bank            INR 1000
    equity:opening

2026-11-02 Salary
    assets:bank            INR 30000
    income:salary

2026-11-05 Lunch
    expenses:food          INR 500
    assets:bank

2026-11-07 Loan drawdown
    assets:bank            INR 10000
    liabilities:loan
`;

const MULTI = `
account assets:bank  ; type: A
account assets:wallet  ; type: A
account liabilities:card  ; type: L
account equity:open  ; type: E
account income:salary  ; type: R
account income:freelance  ; type: R
account expenses:food  ; type: X
account expenses:travel  ; type: X

2026-11-01 Opening
    assets:bank    INR 5000
    assets:wallet  USD 200
    equity:open

2026-11-03 Salary
    assets:bank    INR 20000
    income:salary

2026-11-04 Freelance
    assets:wallet  USD 300
    income:freelance

2026-11-06 Dinner
    expenses:food  INR 800
    assets:bank

2026-11-08 Flight
    expenses:travel  USD 120
    liabilities:card
`;

const CUSTOM = `
account Wallet:Cash  ; type: A
account Debts:Friend  ; type: L
account Earnings:Job  ; type: R
account Spend:Tea  ; type: X
account Start  ; type: E

2026-11-01 open
    Wallet:Cash  INR 100
    Start

2026-11-02 pay
    Wallet:Cash  INR 900
    Earnings:Job

2026-11-03 borrow
    Wallet:Cash  INR 50
    Debts:Friend

2026-11-04 tea
    Spend:Tea    INR 20
    Wallet:Cash
`;

const UNCLASSIFIED = `
2026-11-01 open
    bank     INR 100
    capital

2026-11-02 tea
    food     INR 20
    bank
`;

const REFUND = `
account assets:bank  ; type: A
account equity:open  ; type: E
account expenses:food  ; type: X
account expenses:fees  ; type: X

2026-11-01 open
    assets:bank  INR 1000
    equity:open

2026-11-02 groceries
    expenses:food  INR 500
    assets:bank

2026-11-03 refund of groceries
    assets:bank    INR 100
    expenses:food  INR -100

2026-11-04 split transaction
    expenses:food  INR 300
    expenses:fees  INR 50
    assets:bank
`;

const BOUNDARY = `
account assets:bank  ; type: A
account equity:open  ; type: E
account expenses:food  ; type: X

2026-10-31 open
    assets:bank  INR 1000
    equity:open

2026-11-30 last day of November
    expenses:food  INR 10
    assets:bank

2026-12-01 first day of December
    expenses:food  INR 99
    assets:bank
`;

const CASH = `
account assets:bank  ; type: C
account assets:fd  ; type: A
account income:salary  ; type: R
account equity:open  ; type: E

2026-10-01 open
    assets:bank  INR 1000
    equity:open

2026-11-02 salary
    assets:bank  INR 30000
    income:salary

2026-11-03 fixed deposit
    assets:fd    INR 5000
    assets:bank
`;

const S = (sections, net) => ({ sections, net });
const sec = (rows, total) => ({ rows, total });
const EMPTY2 = (a, b) => S({ [a]: sec({}, {}), [b]: sec({}, {}) }, {});

/* ------------------------------------------------------------------- cases */
const CASES = [
  { name: "Balance Sheet, as of today: assets 40500, liabilities 10000, net assets 30500",
    journal: BASE, report: "balancesheet", query: "date:..2026-11-17",
    expect: S({ Assets: sec({ "assets:bank": { INR: 40500 } }, { INR: 40500 }),
                Liabilities: sec({ "liabilities:loan": { INR: 10000 } }, { INR: 10000 }) }, { INR: 30500 }) },

  { name: "Income Statement, November to date: revenues 30000, expenses 500, net 29500",
    journal: BASE, report: "incomestatement", query: "date:2026-11-01..2026-11-17",
    expect: S({ Revenues: sec({ "income:salary": { INR: 30000 } }, { INR: 30000 }),
                Expenses: sec({ "expenses:food": { INR: 500 } }, { INR: 500 }) }, { INR: 29500 }) },

  { name: "Balance Sheet is HISTORICAL: a begin date must not drop earlier postings (opening balance)",
    journal: BASE, report: "balancesheet", query: "date:2026-11-01..2026-11-17",
    expect: S({ Assets: sec({ "assets:bank": { INR: 40500 } }, { INR: 40500 }),
                Liabilities: sec({ "liabilities:loan": { INR: 10000 } }, { INR: 10000 }) }, { INR: 30500 }) },

  { name: "Balance Sheet as of 31 Oct (exclusive end 1 Nov): only the opening balance",
    journal: BASE, report: "balancesheet", query: "date:..2026-11-01",
    expect: S({ Assets: sec({ "assets:bank": { INR: 1000 } }, { INR: 1000 }), Liabilities: sec({}, {}) }, { INR: 1000 }) },

  { name: "Income Statement for a period without activity: no rows, NO totals (missing data is not zero)",
    journal: BASE, report: "incomestatement", query: "date:2026-12-01..2026-12-17",
    expect: EMPTY2("Revenues", "Expenses") },

  { name: "Income Statement for the previous month (October): nothing is revenue or expense",
    journal: BASE, report: "incomestatement", query: "date:2026-10-01..2026-11-01",
    expect: EMPTY2("Revenues", "Expenses") },

  { name: "Period ending on the last day of a month: 30 Nov included, 1 Dec excluded",
    journal: BOUNDARY, report: "incomestatement", query: "date:2026-11-01..2026-12-01",
    expect: S({ Revenues: sec({}, {}), Expenses: sec({ "expenses:food": { INR: 10 } }, { INR: 10 }) }, { INR: -10 }) },

  { name: "Multiple commodities are never merged: Balance Sheet",
    journal: MULTI, report: "balancesheet", query: "date:..2026-11-17",
    expect: S({ Assets: sec({ "assets:bank": { INR: 24200 }, "assets:wallet": { USD: 500 } }, { INR: 24200, USD: 500 }),
                Liabilities: sec({ "liabilities:card": { USD: 120 } }, { USD: 120 }) }, { INR: 24200, USD: 380 }) },

  { name: "Multiple commodities are never merged: Income Statement",
    journal: MULTI, report: "incomestatement", query: "date:2026-11-01..2026-11-17",
    expect: S({ Revenues: sec({ "income:freelance": { USD: 300 }, "income:salary": { INR: 20000 } }, { INR: 20000, USD: 300 }),
                Expenses: sec({ "expenses:food": { INR: 800 }, "expenses:travel": { USD: 120 } }, { INR: 800, USD: 120 }) },
              { INR: 19200, USD: 180 }) },

  { name: "Custom account names work when types are declared: Balance Sheet",
    journal: CUSTOM, report: "balancesheet", query: "date:..2026-11-17",
    expect: S({ Assets: sec({ "Wallet:Cash": { INR: 1030 } }, { INR: 1030 }),
                Liabilities: sec({ "Debts:Friend": { INR: 50 } }, { INR: 50 }) }, { INR: 980 }) },

  { name: "Custom account names work when types are declared: Income Statement",
    journal: CUSTOM, report: "incomestatement", query: "date:2026-11-01..2026-11-17",
    expect: S({ Revenues: sec({ "Earnings:Job": { INR: 900 } }, { INR: 900 }),
                Expenses: sec({ "Spend:Tea": { INR: 20 } }, { INR: 20 }) }, { INR: 880 }) },

  { name: "Unclassified account names: statements are EMPTY (no name guessing), not zero",
    journal: UNCLASSIFIED, report: "balancesheet", query: "date:..2026-11-17", expect: EMPTY2("Assets", "Liabilities") },

  { name: "Refund / reversal and a split transaction (expenses only: net is negative)",
    journal: REFUND, report: "incomestatement", query: "date:2026-11-01..2026-11-17",
    expect: S({ Revenues: sec({}, {}),
                Expenses: sec({ "expenses:fees": { INR: 50 }, "expenses:food": { INR: 700 } }, { INR: 750 }) }, { INR: -750 }) },

  { name: "Refund / reversal: Balance Sheet reflects the same postings",
    journal: REFUND, report: "balancesheet", query: "date:..2026-11-17",
    expect: S({ Assets: sec({ "assets:bank": { INR: 250 } }, { INR: 250 }), Liabilities: sec({}, {}) }, { INR: 250 }) },

  { name: "Cash Flow: per-period change of Cash-type accounts only",
    journal: CASH, report: "cashflow", query: "date:2026-11-01..2026-11-17",
    expect: S({ "Cash flows": sec({ "assets:bank": { INR: 25000 } }, { INR: 25000 }) }, { INR: 25000 }) },

  { name: "Balance Sheet counts Cash-type accounts as assets (and other assets too)",
    journal: CASH, report: "balancesheet", query: "date:..2026-11-17",
    expect: S({ Assets: sec({ "assets:bank": { INR: 26000 }, "assets:fd": { INR: 5000 } }, { INR: 31000 }), Liabilities: sec({}, {}) }, { INR: 31000 }) },
];

/* ------------------------------------------------------------------- tests */
test("engine advertises CLI-faithful statements (frontend refuses to show statements without this)", () => {
  assert.ok(info.features?.includes("statements-cli-semantics"),
    `bridgeVersion ${info.bridgeVersion}, features ${JSON.stringify(info.features)}: this build predates the statement fix`);
});

for (const c of CASES) {
  test(`engine: ${c.name}`, async () => {
    const loaded = await engine.load(c.journal);
    assert.ok(loaded.ok, loaded.error);
    const res = await engine.report(c.report, c.query);
    assert.ok(res.ok, res.error);
    assert.deepStrictEqual(normalizeStatement(res.data), c.expect);
  });

  test(`oracle (hledger CLI agrees with the literal expectation): ${c.name}`, { skip: !cliAvailable() && "no native hledger on PATH" }, () => {
    assert.deepStrictEqual(cliStatement(CMD[c.report], c.journal, c.query), c.expect);
  });
}

test("account-type diagnostic: unclassified accounts are reported as null (and typed ones as their type)", async (t) => {
  if (!info.features?.includes("account-types")) return t.skip("build predates the account-types diagnostic");
  await engine.load(UNCLASSIFIED);
  let res = await engine.report("accounttypes");
  assert.ok(res.ok, res.error);
  assert.deepStrictEqual(res.data, [{ account: "bank", type: null }, { account: "capital", type: null }, { account: "food", type: null }]);
  await engine.load(CUSTOM);
  res = await engine.report("accounttypes");
  const types = Object.fromEntries(res.data.map((r) => [r.account, r.type]));
  assert.deepStrictEqual(types, { "Debts:Friend": "Liability", "Earnings:Job": "Revenue", Start: "Equity", "Spend:Tea": "Expense", "Wallet:Cash": "Asset" });
});

test("budget: report works with periodic rules and degrades quietly without them", async () => {
  await engine.load(`~ monthly
    expenses:food  INR 3000
    assets:bank

account assets:bank  ; type: A
account expenses:food  ; type: X
2026-11-02 lunch
    expenses:food  INR 500
    assets:bank
`);
  let res = await engine.report("budget", "date:2026-11-01..2026-12-01");
  assert.ok(res.ok, res.error);
  assert.ok(res.data.prRows.length > 0, "budget rows exist when a periodic rule exists");
  await engine.load(`2026-11-02 lunch
    expenses:food  INR 500
    assets:bank
`);
  res = await engine.report("budget", "date:2026-11-01..2026-12-01");
  assert.ok(res.ok === true || typeof res.error === "string", "budget without rules returns a well-formed result");
});
