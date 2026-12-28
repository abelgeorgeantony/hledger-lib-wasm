// Tests for nested virtual root filePath, relative includes (sibling, subfolder, ../, globs),
// canonical source paths, verbatim included rawText, multi-file mutations, CSV/rules includes,
// and VirtualFS edge cases.
import test, { before, after } from "node:test";
import assert from "node:assert/strict";
import { HledgerSession, VirtualFS } from "../js/hledger.js";

let session;

before(async () => {
  session = await HledgerSession.init({ isolated: true });
});

after(async () => {
  if (session) await session.dispose();
});

test("engineInfo advertises vfs-paths and root-filepath features", async () => {
  const info = await session.engineInfo();
  assert.equal(info.ok, true);
  assert.ok(info.features.includes("vfs-paths"), "missing vfs-paths feature");
  assert.ok(info.features.includes("root-filepath"), "missing root-filepath feature");
});

test("nested root journal resolves sibling, subfolder, parent (..), and glob includes with clean canonical paths", async () => {
  session.fs.clear();

  const accounts = `account assets:bank  ; type: A
account expenses:food  ; type: X
account equity:open  ; type: E

2025-01-01 Opening  ; parent-comment
    assets:bank  $1000
    equity:open
`;
  const jan = `2025-01-15 Groceries  ; sibling-comment
    expenses:food  $40
    assets:bank
`;
  const feb = `2025-02-10 Bakery  ; sub-comment
    expenses:food  $15
    assets:bank
`;
  const main2025 = `include ../accounts.journal
include jan.journal
include q1/feb.journal

2025-03-01 Dinner  ; root-comment
    expenses:food  $25
    assets:bank
`;

  session.fs.setFile("accounts.journal", accounts);
  session.fs.setFile("2025/jan.journal", jan);
  session.fs.setFile("2025/q1/feb.journal", feb);
  session.fs.setFile("2025/2025.journal", main2025);

  const loaded = await session.loadJournal(main2025, { filePath: "2025/2025.journal" });
  assert.equal(loaded.ok, true, loaded.error);
  assert.equal(loaded.filePath, "2025/2025.journal");
  assert.equal(session.loadInfo.filePath, "2025/2025.journal");
  assert.equal(loaded.txnCount, 4);
  assert.equal(loaded.fileCount, 4);

  const txns = await session.getJournalJSON();
  assert.equal(txns.ok, true, txns.error);
  assert.deepStrictEqual(
    txns.data.map((t) => [t.description, t.source, t.editable]),
    [
      ["Opening", "accounts.journal", false],
      ["Groceries", "2025/jan.journal", false],
      ["Bakery", "2025/q1/feb.journal", false],
      ["Dinner", "2025/2025.journal", true],
    ]
  );

  // Never leaks uncollapsed "2025/../accounts.journal"
  assert.ok(txns.data.every((t) => !t.source.includes("..")));
  // Verbatim comments preserved in included rawText too
  assert.match(txns.data[0].rawText, /parent-comment/);
  assert.match(txns.data[1].rawText, /sibling-comment/);
  assert.match(txns.data[2].rawText, /sub-comment/);
  assert.match(txns.data[3].rawText, /root-comment/);

  // files and stats reports show real canonical root and included paths
  const filesRep = await session.files();
  assert.equal(filesRep.ok, true, filesRep.error);
  assert.deepStrictEqual(
    filesRep.data.files.map((f) => f.path),
    ["2025/2025.journal", "accounts.journal", "2025/jan.journal", "2025/q1/feb.journal"]
  );

  const statsRep = await session.stats();
  assert.equal(statsRep.ok, true, statsRep.error);
  assert.equal(statsRep.data.mainFile, "2025/2025.journal");
  assert.equal(statsRep.data.fileCount, 4);

  // directives also report clean canonical paths
  const dirs = await session.getDirectives();
  assert.equal(dirs.ok, true, dirs.error);
  assert.equal(dirs.data.accounts[0].sourcePos.file, "accounts.journal");
});

test("glob include (*.journal) inside nested folder excludes the root file itself even when present in VFS", async () => {
  session.fs.clear();
  const root = `include *.journal

2025-03-01 Main
    expenses:food  $10
    assets:bank
`;
  session.fs.setFile("2025/2025.journal", root);
  session.fs.setFile("2025/a.journal", "2025-01-01 From A\n    expenses:food  $20\n    assets:bank\n");
  session.fs.setFile("2025/b.journal", "2025-02-01 From B\n    expenses:food  $30\n    assets:bank\n");

  const loaded = await session.loadJournal(root, { filePath: "2025/2025.journal" });
  assert.equal(loaded.ok, true, loaded.error);
  assert.equal(loaded.txnCount, 3, "must not double-include 2025/2025.journal itself");

  const txns = await session.getJournalJSON();
  assert.deepStrictEqual(
    txns.data.map((t) => [t.description, t.source]),
    [
      ["From A", "2025/a.journal"],
      ["From B", "2025/b.journal"],
      ["Main", "2025/2025.journal"],
    ]
  );
});

test("nested root journal mutations (add, preview, update, delete, multi-file chained edits) preserve relative includes", async () => {
  session.fs.clear();
  const accounts = `2025-01-01 Opening
    assets:bank  $1000
    equity:open
`;
  const jan = `2025-01-10 Coffee
    expenses:food  $5
    assets:bank

2025-01-12 Tea
    expenses:food  $4
    assets:bank
`;
  const main = `include ../accounts.journal
include jan.journal

2025-01-20 Lunch
    expenses:food  $15
    assets:bank
`;
  session.fs.setFile("accounts.journal", accounts);
  session.fs.setFile("2025/jan.journal", jan);
  session.fs.setFile("2025/main.journal", main);

  // Also test 3-argument loadJournal(text, forecastBool, { filePath }) compatibility
  const loaded = await session.loadJournal(main, false, { filePath: "2025/main.journal" });
  assert.equal(loaded.ok, true, loaded.error);

  // Preview transaction against nested root
  const prev = await session.previewTransaction("2025-01-25 Snack\n    expenses:food  $6\n    assets:bank\n");
  assert.equal(prev.ok, true, prev.error);
  assert.equal(prev.transaction.source, "2025/main.journal");

  // Add transaction to nested root
  const added = await session.balanceTransaction("2025-01-25 Snack\n    expenses:food  $6\n    assets:bank\n");
  assert.equal(added.ok, true, added.error);
  assert.match(added.rawText, /include \.\.\/accounts\.journal/);
  assert.match(added.rawText, /Snack/);

  // Direct update of transaction in parent ../accounts.journal
  const updParent = await session.updateTransactionInFile(0, "2025-01-01 Opening Updated\n    assets:bank  $1200\n    equity:open");
  assert.equal(updParent.ok, true, updParent.error);
  assert.equal(updParent.file, "accounts.journal");
  assert.match(updParent.rawText, /\$1200/);

  // Chained update of transaction in sibling 2025/jan.journal (without touching VFS yet)
  const updSibling = await session.updateTransactionInFile(1, "2025-01-10 Espresso\n    expenses:food  $8\n    assets:bank");
  assert.equal(updSibling.ok, true, updSibling.error);
  assert.equal(updSibling.file, "2025/jan.journal");
  assert.match(updSibling.rawText, /Espresso/);

  // Root updateTransactionInFile reports real root filePath
  const updRoot = await session.updateTransactionInFile(3, "2025-01-20 Big Lunch\n    expenses:food  $20\n    assets:bank");
  assert.equal(updRoot.ok, true, updRoot.error);
  assert.equal(updRoot.file, "2025/main.journal");

  // Verify combined balance reflects all chained edits: 1200 - 8 - 4 - 20 - 6 = 1162
  const bal = await session.balance("acct:assets:bank");
  assert.equal(bal.ok, true, bal.error);
  assert.equal(bal.data[1][0].aquantity.floatingPoint, 1162);

  // Batch delete in sibling included file
  const delInc = await session.deleteTransactionsInFile([2]);
  assert.equal(delInc.ok, true, delInc.error);
  assert.equal(delInc.file, "2025/jan.journal");
  assert.equal(delInc.deleted, 1);
  assert.ok(!delInc.rawText.includes("Tea"));
  assert.ok(delInc.rawText.includes("Espresso"), "earlier in-memory edit to jan.journal must remain");

  // Delete in root file via deleteTransactionsInFile reports real root filePath
  const delRoot = await session.deleteTransactionsInFile([3]);
  assert.equal(delRoot.ok, true, delRoot.error);
  assert.equal(delRoot.file, "2025/main.journal");
  assert.equal(delRoot.deleted, 1);
});

test("nested journal including ../imports/bank.csv and parseCsv with nested filePath + rules include", async () => {
  session.fs.clear();
  session.fs.setFile("imports/common.rules", "account1 assets:bank\naccount2 expenses:misc\n");
  session.fs.setFile("imports/bank.csv", "Date,Desc,Amount\n2025-04-01,Cafe,-7.50\n");
  session.fs.setFile("imports/bank.csv.rules", "skip 1\ninclude common.rules\nfields date, description, amount\ncurrency $\n");

  const nestedJournal = `include ../imports/bank.csv

2025-04-02 Cash
    expenses:misc  $2.50
    assets:bank
`;
  const loaded = await session.loadJournal(nestedJournal, { filePath: "2025/april.journal" });
  assert.equal(loaded.ok, true, loaded.error);
  const txns = await session.getJournalJSON();
  assert.equal(txns.data.length, 2);
  assert.equal(txns.data[0].source, "imports/bank.csv");
  assert.equal(txns.data[1].source, "2025/april.journal");

  // Standalone parseCsv with filePath resolves `include common.rules` relative to imports/
  const csvRes = await session.parseCsv(
    "Date,Desc,Amount\n2025-04-01,Cafe,-7.50\n",
    "skip 1\ninclude common.rules\nfields date, description, amount\ncurrency $\n",
    { filePath: "imports/bank.csv" }
  );
  assert.equal(csvRes.ok, true, csvRes.error);
  assert.equal(csvRes.txnCount, 1);
});

test("nested root works even when root file itself is not yet stored in VFS, and invalid filePath fails cleanly", async () => {
  session.fs.clear();
  session.fs.setFile("2025/inc.journal", "2025-05-01 Unsaved Root Test\n    assets:bank  $50\n    equity:open\n");

  const loaded = await session.loadJournal("include inc.journal\n", { filePath: "2025/unsaved.journal" });
  assert.equal(loaded.ok, true, loaded.error);
  assert.equal(loaded.txnCount, 1);

  const badTraversal = await session.loadJournal("2025-01-01 x\n    a  $1\n    b\n", { filePath: "../escape.journal" });
  assert.equal(badTraversal.ok, false);
  assert.match(badTraversal.error, /parent traversal|invalid filePath/i);

  const badNul = await session.loadJournal("2025-01-01 x\n    a  $1\n    b\n", { filePath: "bad\0name.journal" });
  assert.equal(badNul.ok, false);
  assert.match(badNul.error, /NUL|invalid filePath/i);
});

test("VirtualFS handles file-vs-directory replacement without leaving stale entries", () => {
  const vfs = new VirtualFS();
  vfs.setFile("foo", "file-content");
  assert.equal(vfs.hasFile("foo"), true);
  vfs.setFile("foo/bar.journal", "nested");
  assert.equal(vfs.hasFile("foo"), false);
  assert.equal(vfs.hasFile("foo/bar.journal"), true);
  assert.deepStrictEqual(vfs.stat("foo"), { type: "directory", path: "foo", size: 0 });

  vfs.setFile("foo", "back-to-file");
  assert.equal(vfs.hasFile("foo"), true);
  assert.equal(vfs.hasFile("foo/bar.journal"), false);
  assert.equal(vfs.stat("foo").type, "file");
});
