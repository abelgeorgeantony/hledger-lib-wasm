// Comprehensive tests for Bridge v4 rich getJournalJSON, getDirectives, source-level
// inspectTimeclock / inspectTimedot, multi-file mutations (_fileoverrides), previewTransaction,
// formatTransaction, rich InputOpts, CSV/TSV/SSV + Cassava preview + warnings channel,
// CRLF preservation, and directive-injection guards.
import test, { before, after } from "node:test";
import assert from "node:assert/strict";
import { HledgerSession } from "../js/hledger.js";

let session;

before(async () => {
  session = await HledgerSession.init();
});

after(async () => {
  if (session) await session.dispose();
});

test("Rich getJournalJSON exposes sourceSpan, structured amounts, status, code, payee/note, tags, realness, assertion, generated flags", async () => {
  const journal = `commodity $1,000.00
= expenses:food
    (budget:food)  *-1

2026-01-15=2026-01-16 * (INV-42) Coffee Shop | morning latte ; project:demo
    ; posting date & virtual test
    expenses:food     $4.50  ; date:2026-01-15, item:coffee
    assets:bank      -$4.50 = $95.50
`;
  const loaded = await session.loadFile(journal, "journal", { auto: true });
  assert.equal(loaded.ok, true, loaded.error);

  const res = await session.getJournalJSON();
  assert.equal(res.ok, true, res.error);
  assert.equal(res.data.length, 1);

  const t = res.data[0];
  assert.equal(t.date, "2026-01-15");
  assert.equal(t.date2, "2026-01-16");
  assert.equal(t.status, "Cleared");
  assert.equal(t.code, "INV-42");
  assert.equal(t.payee, "Coffee Shop");
  assert.equal(t.note, "morning latte");
  assert.equal(t.isGenerated, false);
  assert.equal(t.isModified, true);
  assert.deepStrictEqual(t.sourceSpan, { startLine: 5, endLine: 8 });
  assert.ok(t.tags.some(([k, v]) => k === "project" && v === "demo"));

  const foodP = t.postings.find((p) => p.account === "expenses:food");
  assert.ok(foodP);
  assert.equal(foodP.amounts.length, 1);
  assert.equal(foodP.amounts[0].acommodity, "$");
  assert.equal(foodP.amounts[0].aquantity.floatingPoint, 4.5);
  assert.equal(foodP.realness, "RealPosting");
  assert.equal(foodP.date, "2026-01-15");
  assert.equal(foodP.isGenerated, false);

  const bankP = t.postings.find((p) => p.account === "assets:bank");
  assert.ok(bankP.balanceAssertion);
  assert.equal(bankP.balanceAssertion.amount.aquantity.floatingPoint, 95.5);
  assert.equal(bankP.balanceAssertion.inclusive, false);
  assert.equal(bankP.balanceAssertion.total, false);

  const autoP = t.postings.find((p) => p.account === "budget:food");
  assert.ok(autoP);
  assert.equal(autoP.realness, "VirtualPosting");
  assert.equal(autoP.isGenerated, true);
});

test("getDirectives exposes accounts, commodities, payees, tags, periodic txns, modifiers, asserts, aliases, includes, and jitems", async () => {
  session.fs.clear();
  session.fs.setFile("extra.journal", "2026-01-02 From Inc\n    expenses:food  $10\n    assets:bank\n");
  const journal = `; top comment
commodity $1,000.00
account assets:bank    ; type: A, bank:main
account expenses:food  ; type: X
payee Acme Corp
tag project
alias coffee = expenses:food
assert none  acct:assets:bank balance:<0

~ monthly from 2026-01-01
    expenses:food  $300
    assets:bank

= expenses:food
    (budget:food)  *-1

include extra.journal

2026-01-01 Opening
    assets:bank  $1000
    equity:open
`;
  const loaded = await session.loadJournal(journal);
  assert.equal(loaded.ok, true, loaded.error);

  const dir = await session.getDirectives();
  assert.equal(dir.ok, true, dir.error);
  assert.equal(dir.data.accounts.length, 2);
  assert.equal(dir.data.accounts[0].account, "assets:bank");
  assert.equal(dir.data.accounts[0].type, "Asset");
  assert.equal(dir.data.commodities.length, 1);
  assert.equal(dir.data.commodities[0].symbol, "$");
  assert.equal(dir.data.payees[0].payee, "Acme Corp");
  assert.equal(dir.data.tags[0].tag, "project");
  assert.equal(dir.data.periodicTransactions.length, 1);
  assert.equal(dir.data.transactionModifiers.length, 1);
  assert.equal(dir.data.asserts.length, 1);
  assert.equal(dir.data.asserts[0].quantifier, "none");
  assert.equal(dir.data.aliases.length, 1);
  assert.equal(dir.data.files.length, 2);
  assert.ok(dir.data.items.length > 0);
});

test("Source-level inspectTimeclock returns raw entries, paired & open sessions, midnight metadata, and non-fatal diagnostics", async () => {
  const tc = `; comment
i 2026-11-02 22:00:00 work:coding  ship feature ; project:wasm
o 2026-11-03 01:30:00
o 2026-11-03 02:00:00
bogus bad line
i 2026-11-03 09:00:00 work:review  code review
`;
  const res = await session.inspectTimeclock(tc, { now: "2026-11-03 10:30:00" });
  assert.equal(res.ok, true, res.error);
  assert.equal(res.data.entries.length, 4);
  assert.equal(res.data.entries[0].sourceLine, 2);
  assert.equal(res.data.entries[0].account, "work:coding");
  assert.equal(res.data.entries[0].description, "ship feature");
  assert.deepStrictEqual(res.data.entries[0].tags, [["project", "wasm"]]);

  assert.equal(res.data.sessions.length, 2);
  const closed = res.data.sessions[0];
  assert.equal(closed.isOpen, false);
  assert.equal(closed.crossesMidnight, true);
  assert.equal(closed.durationHours, 3.5);
  assert.equal(closed.startLine, 2);
  assert.equal(closed.endLine, 3);

  const open = res.data.sessions[1];
  assert.equal(open.isOpen, true);
  assert.equal(open.durationHours, 1.5);
  assert.equal(open.startLine, 6);
  assert.equal(open.endLine, null);

  // Diagnostics keep orphan clock-out and bogus syntax line visible without aborting
  const codes = res.data.diagnostics.map((d) => d.code);
  assert.ok(codes.includes("orphan-clockout"), `expected orphan-clockout in ${JSON.stringify(codes)}`);
  assert.ok(codes.includes("invalid-code"), `expected invalid-code in ${JSON.stringify(codes)}`);
});

test("Source-level inspectTimedot returns day blocks, entries with exact hours & letter tags, and non-fatal diagnostics", async () => {
  const td = `2026-11-02 Monday ; sprint:5
work:dev  .... ..
work:meet  20m
bad:qty  99lightyears
x:y  AAB

2026-11-03
work:dev  1.5h
`;
  const res = await session.inspectTimedot(td);
  assert.equal(res.ok, true, res.error);
  assert.equal(res.data.days.length, 2);
  assert.equal(res.data.days[0].date, "2026-11-02");
  assert.equal(res.data.days[0].description, "Monday");
  assert.equal(res.data.days[0].sourceLine, 1);

  const devEntry = res.data.entries.find((e) => e.sourceLine === 2);
  assert.equal(devEntry.hours, 1.5);
  assert.equal(devEntry.rawNotation, ".... ..");

  const meetEntry = res.data.entries.find((e) => e.sourceLine === 3);
  assert.ok(Math.abs(meetEntry.hours - 1 / 3) < 1e-9);

  const letterEntry = res.data.entries.find((e) => e.sourceLine === 5);
  assert.equal(letterEntry.hours, 0.75);
  assert.deepStrictEqual(letterEntry.letterGroups, [
    { letter: "A", hours: 0.5 },
    { letter: "B", hours: 0.25 },
  ]);

  assert.equal(res.data.diagnostics.length, 1);
  assert.equal(res.data.diagnostics[0].line, 4);
  assert.equal(res.data.diagnostics[0].code, "invalid-quantity");
});

test("Multi-file mutations (updateTransactionInFile, deleteTransactionsInFile) use _fileoverrides cleanly", async () => {
  session.fs.clear();
  session.fs.setFile("sub/inc.journal", `2026-10-01 Inc One
    assets:bank  $100
    equity:open

2026-10-02 Inc Two
    assets:bank  $200
    equity:open
`);
  const main = `include sub/inc.journal

2026-11-01 Main One
    expenses:food  $10
    assets:bank
`;
  assert.equal((await session.loadJournal(main)).ok, true);

  // Edit transaction 0 (in sub/inc.journal)
  const upd = await session.updateTransactionInFile(0, "2026-10-01 Inc One Edited\n    assets:bank  $150\n    equity:open");
  assert.equal(upd.ok, true, upd.error);
  assert.equal(upd.file, "sub/inc.journal");
  assert.match(upd.rawText, /Inc One Edited/);
  assert.match(upd.rawText, /\$150/);

  // Handle immediately reflects updated balance without even rewriting VFS yet
  const bal1 = await session.balance("acct:assets:bank");
  assert.equal(bal1.data[1][0].aquantity.floatingPoint, 340);

  // Delete transaction 1 (in sub/inc.journal)
  const del = await session.deleteTransactionsInFile([1]);
  assert.equal(del.ok, true, del.error);
  assert.equal(del.file, "sub/inc.journal");
  assert.equal(del.deleted, 1);
  assert.ok(!del.rawText.includes("Inc Two"));
});

test("previewTransaction (dry-run) and formatTransaction (journal & ledger)", async () => {
  const j = `commodity $1,000.00
2026-01-01 Init
    assets:bank  $500
    equity:open
`;
  assert.equal((await session.loadJournal(j)).ok, true);

  const prev = await session.previewTransaction("2026-01-02 Lunch\n    expenses:food  $12.50\n    assets:bank\n");
  assert.equal(prev.ok, true, prev.error);
  assert.match(prev.data, /-\$12\.50|\$-12\.50/);
  assert.equal(prev.transaction.postings.length, 2);

  // Verify preview did NOT mutate the session
  const txns = await session.getJournalJSON();
  assert.equal(txns.data.length, 1);

  const formatted = await session.formatTransaction({
    date: "2026-03-01",
    status: "Cleared",
    code: "CHK-1",
    payee: "Bakery",
    note: "bread",
    postings: [
      { account: "expenses:food", amount: "$6.00" },
      { account: "assets:cash", amount: "$-6.00" },
    ],
  });
  assert.equal(formatted.ok, true, formatted.error);
  assert.match(formatted.data, /2026-03-01 \* \(CHK-1\) Bakery \| bread/);
});

test("CRLF preservation and directive injection guard in mutations", async () => {
  const crlf = "2026-01-01 First\r\n    assets:bank  $10\r\n    equity:open\r\n\r\n2026-01-02 Second\r\n    assets:bank  $20\r\n    equity:open\r\n";
  assert.equal((await session.loadJournal(crlf)).ok, true);

  // rawText has no stray trailing \r (BUG-13 fix)
  const txns = await session.getJournalJSON();
  assert.ok(!txns.data[0].rawText.includes("\r"));

  // Editing preserves consistent CRLF without mixing LF and CRLF
  const upd = await session.updateTransaction(0, "2026-01-01 First Edited\n    assets:bank  $15\n    equity:open");
  assert.equal(upd.ok, true, upd.error);
  const withoutCrlf = upd.rawText.replace(/\r\n/g, "");
  assert.ok(!withoutCrlf.includes("\n"), "all line endings in edited CRLF file remain CRLF");

  // Directive injection is refused in both balanceTransaction and updateTransaction (BUG-21 fix)
  const injAdd = await session.balanceTransaction("account evil:injected\n\n2026-01-03 Valid\n    assets:bank  $1\n    equity:open");
  assert.equal(injAdd.ok, false);
  assert.match(injAdd.error, /directive/i);

  const injUpd = await session.updateTransaction(0, "account evil:injected\n\n2026-01-01 First\n    assets:bank  $10\n    equity:open");
  assert.equal(injUpd.ok, false);
  assert.match(injUpd.error, /directive/i);
});

test("Rich InputOpts: bounded forecast, strict, ignoreAssertions:false, inferCosts, aliases, today", async () => {
  const periodic = `~ monthly from 2026-01-01
    expenses:rent  $100
    assets:bank

2026-01-01 Opening
    assets:bank  $1000
    equity:open
`;
  const bounded = await session.loadFile(periodic, "journal", {
    forecast: { from: "2026-01-01", to: "2026-04-01" },
  });
  assert.equal(bounded.ok, true, bounded.error);
  const txns = await session.getJournalJSON();
  const gen = txns.data.filter((t) => t.isGenerated);
  assert.equal(gen.length, 3, "Jan, Feb, Mar forecast transactions only");

  // strict: true rejects undeclared account
  const strictFail = await session.loadFile("2026-01-01 x\n    undeclared:acct  $5\n    assets:bank\n", "journal", { strict: true });
  assert.equal(strictFail.ok, false);

  // ignoreAssertions: false catches broken balance assertion at load time
  const assertFail = await session.loadFile("2026-01-01 x\n    assets:bank  $10 = $999\n    equity:open\n", "journal", { ignoreAssertions: false });
  assert.equal(assertFail.ok, false);

  // aliases option renames account
  const aliased = await session.loadFile("2026-01-01 x\n    coffee  $5\n    bank\n", "journal", {
    aliases: ["coffee=expenses:food:coffee"],
  });
  assert.equal(aliased.ok, true, aliased.error);
  const accts = await session.accounts();
  assert.ok(accts.data.includes("expenses:food:coffee"));
});

test("CSV/TSV/SSV parsing, Cassava preview, include *.rules, bad CSV never bricks engine (BUG-01, BUG-02, BUG-06)", async () => {
  // Bad CSV date returns { ok: false } and NEVER poisons subsequent calls!
  const badCsv = await session.parseCsv(
    "Date,Desc,Amount\nNOT-A-DATE,Coffee,-5.00\n",
    "skip 1\nfields date, description, amount\naccount1 assets:bank\naccount2 expenses:misc\n"
  );
  assert.equal(badCsv.ok, false);
  assert.match(badCsv.error, /date/i);

  // Subsequent journal load and balance still work cleanly!
  assert.equal((await session.loadJournal("2026-01-01 OK\n    assets:bank  $10\n    equity:open\n")).ok, true);
  assert.equal((await session.balance("")).ok, true);

  // Unbalanced CSV is caught by journalFinalise!
  const unbalCsv = await session.parseCsv(
    "Date,Desc,A1,A2\n2026-01-05,Bad,-5.00,99.00\n",
    "skip 1\nfields date, description, amount1, amount2\naccount1 assets:bank\naccount2 expenses:food\n"
  );
  assert.equal(unbalCsv.ok, false);
  assert.match(unbalCsv.error, /unbalanced/i);

  // TSV format works directly via options.format
  const tsvRes = await session.parseCsv(
    "Date\tDesc\tAmount\n2026-01-10\tTea\t-3.50\n",
    "skip 1\nfields date, description, amount\naccount1 assets:bank\naccount2 expenses:food\n",
    { format: "tsv" }
  );
  assert.equal(tsvRes.ok, true, tsvRes.error);
  assert.equal(tsvRes.txnCount, 1);

  // include *.rules works because HOME=/ is set in WASI env (BUG-06 fix)
  session.fs.clear();
  session.fs.setFiles({
    "bank.csv": "Date,Desc,Amount\n2026-02-01,Cafe,-4.00\n",
    "bank.rules": "source ./bank.csv\nskip 1\nfields date, description, amount\naccount1 assets:bank\naccount2 expenses:food\n",
  });
  const incRules = await session.loadJournal("include bank.rules\n");
  assert.equal(incRules.ok, true, incRules.error);
  assert.equal(incRules.txnCount, 1);

  // Cassava parseCsvPreview
  const prev = await session.parseCsvPreview('Date,Desc,Amount\n2026-01-01,"Coffee, Large",-5.50\n', ",");
  assert.equal(prev.ok, true, prev.error);
  assert.deepStrictEqual(prev.data.headers, ["Date", "Desc", "Amount"]);
  assert.deepStrictEqual(prev.data.rows[1], ["2026-01-01", "Coffee, Large", "-5.50"]);
  assert.equal(prev.data.rowCount, 2);

  // BUG-02: CSV handles are read-only with accurate blockedReason and upfront refusal on mutation
  const okCsv = await session.parseCsv(
    "Date,Desc,Amount\n2026-01-10,Coffee,-5.00\n",
    "skip 1\nfields date, description, amount\naccount1 assets:bank\naccount2 expenses:food\n"
  );
  assert.equal(okCsv.ok, true, okCsv.error);
  const csvJson = await session.getJournalJSON();
  assert.equal(csvJson.ok, true);
  assert.equal(csvJson.format, "csv");
  assert.equal(csvJson.data[0].editable, false);
  assert.match(csvJson.data[0].blockedReason, /CSV\/delimited/i);
  assert.doesNotMatch(csvJson.data[0].blockedReason, /included file/i);

  const csvMut = await session.balanceTransaction("2026-01-11 Tea\n    expenses:food  $3\n    assets:bank\n");
  assert.equal(csvMut.ok, false);
  assert.match(csvMut.error, /CSV\/delimited|read-only/i);
  assert.doesNotMatch(csvMut.error, /unexpected/i);
});

test("BUG-27: inspectTimedot matches hledger TimedotReader separator rules, leading-dot numbers, and warns on single-space quantities", async () => {
  const td = `2026-11-02
work.a .
work.b\t....
work.c  .5h
work.d  ....
client work
`;
  const insp = await session.inspectTimedot(td);
  assert.equal(insp.ok, true, insp.error);

  // Match hledger's TimedotReader (requires 2+ spaces/tabs; single space or single tab stays part of account name)
  const loaded = await session.loadTimedot(td);
  assert.equal(loaded.ok, true, loaded.error);
  const j = await session.getJournalJSON();
  const hledgerHours = j.data[0].postings.map((p) => [p.account, p.amounts[0].aquantity.floatingPoint]);
  const inspectHours = insp.data.entries.map((e) => [e.account, e.hours]);
  assert.deepStrictEqual(inspectHours, hledgerHours);

  // Leading-dot number (.5h) parses as 0.5h
  const c = insp.data.entries.find((e) => e.account === "work.c");
  assert.equal(c.hours, 0.5);

  // Single-space / single-tab quantity-like tails emit warning diagnostics, while multi-word account "client work" does NOT
  const sepDiags = insp.data.diagnostics.filter((d) => d.code === "single-space-separator");
  assert.equal(sepDiags.length, 2);
  assert.deepStrictEqual(sepDiags.map((d) => d.line), [2, 3]);
  assert.equal(sepDiags.every((d) => d.severity === "warning"), true);
});

test("BUG-21: balanceTransaction and previewTransaction auto-close unclosed apply account by default (with opt-out)", async () => {
  const unclosed = `apply account expenses
2026-01-01 Coffee
    food  $5
    cash
`;
  assert.equal((await session.loadJournal(unclosed)).ok, true);

  // Dry-run preview closes apply account so full account names are not double-prefixed
  const prev = await session.previewTransaction("2026-01-02 Rent\n    expenses:rent  $10\n    assets:cash\n");
  assert.equal(prev.ok, true, prev.error);
  assert.deepStrictEqual(
    prev.transaction.postings.map((p) => p.account),
    ["expenses:rent", "assets:cash"]
  );
  assert.ok(prev.warnings.some((w) => /end apply account/i.test(w)));

  // Commit with default closeApplyAccount: true inserts end apply account and keeps accounts clean
  const added = await session.balanceTransaction("2026-01-02 Rent\n    expenses:rent  $10\n    assets:cash\n");
  assert.equal(added.ok, true, added.error);
  assert.match(added.rawText, /end apply account/);
  const txns = await session.getJournalJSON();
  assert.deepStrictEqual(
    txns.data[1].postings.map((p) => p.account),
    ["expenses:rent", "assets:cash"]
  );

  // Opt-out { closeApplyAccount: false } preserves open apply account scope and warns
  assert.equal((await session.loadJournal(unclosed)).ok, true);
  const inherited = await session.balanceTransaction("2026-01-02 Lunch\n    food  $8\n    cash\n", {
    closeApplyAccount: false,
  });
  assert.equal(inherited.ok, true, inherited.error);
  assert.ok(!inherited.rawText.includes("end apply account"));
  assert.ok(inherited.warnings.some((w) => /inherits that prefix/i.test(w)));
  const txns2 = await session.getJournalJSON();
  assert.deepStrictEqual(
    txns2.data[1].postings.map((p) => p.account),
    ["expenses:food", "expenses:cash"]
  );
});

test("BUG-30: chained edits across two different included files (and root) stay consistent without rewriting VFS", async () => {
  session.fs.clear();
  session.fs.setFiles({
    "incA.journal": "2026-01-01 From A\n    assets:bank  $10\n    equity:open\n",
    "incB.journal": "2026-01-02 From B\n    assets:bank  $20\n    equity:open\n",
  });
  const root = "include incA.journal\ninclude incB.journal\n\n2026-01-03 Root\n    assets:bank  $5\n    equity:open\n";
  assert.equal((await session.loadJournal(root)).ok, true);

  // Edit incA ($10 -> $100) without persisting to VFS
  const editA = await session.updateTransactionInFile(0, "2026-01-01 From A Edited\n    assets:bank  $100\n    equity:open");
  assert.equal(editA.ok, true, editA.error);
  assert.equal(editA.file, "incA.journal");

  // Edit incB ($20 -> $200) without persisting incA to VFS — incA must NOT revert!
  const editB = await session.updateTransactionInFile(1, "2026-01-02 From B Edited\n    assets:bank  $200\n    equity:open");
  assert.equal(editB.ok, true, editB.error);
  assert.equal(editB.file, "incB.journal");

  const bal1 = await session.balance("acct:assets:bank");
  assert.equal(bal1.data[1][0].aquantity.floatingPoint, 305);

  // Appending to root must ALSO keep both incA and incB in-memory edits intact!
  const addRoot = await session.balanceTransaction("2026-01-04 Root Two\n    assets:bank  $50\n    equity:open\n");
  assert.equal(addRoot.ok, true, addRoot.error);
  const bal2 = await session.balance("acct:assets:bank");
  assert.equal(bal2.data[1][0].aquantity.floatingPoint, 355);

  // Deleting from incA must keep incB's edit intact!
  const delA = await session.deleteTransactionsInFile([0]);
  assert.equal(delA.ok, true, delA.error);
  const bal3 = await session.balance("acct:assets:bank");
  assert.equal(bal3.data[1][0].aquantity.floatingPoint, 255);
});
