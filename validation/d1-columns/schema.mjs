import assert from "node:assert/strict";
import {execFileSync} from "node:child_process";
import {mkdtempSync, readFileSync, rmSync, writeFileSync} from "node:fs";
import {tmpdir} from "node:os";
import {join} from "node:path";
import {DatabaseSync} from "node:sqlite";
import {fileURLToPath} from "node:url";

const files = ["0001_create_posts", "0002_strict_posts"].map(name =>
  fileURLToPath(new URL(`../../examples/sinatra-blog/migrations/${name}.sql`, import.meta.url)));
const db = new DatabaseSync(":memory:");
try {
  db.exec(readFileSync(files[0], "utf8"));
  const original = db.prepare("SELECT * FROM posts ORDER BY id").all();
  db.exec("SAVEPOINT test; INSERT INTO posts VALUES (90,'binary',x'fe','text')");
  assert.throws(() => db.exec(readFileSync(files[1], "utf8")), /cannot store BLOB/);
  db.exec("ROLLBACK TO test; RELEASE test");
  db.exec(readFileSync(files[1], "utf8"));
  assert.deepEqual(db.prepare("SELECT * FROM posts ORDER BY id").all(), original);
  assert.throws(() => db.exec("INSERT INTO posts VALUES (91,'blob',x'ff','body')"), /cannot store BLOB/);
} finally {
  db.close();
}

const dir = mkdtempSync(join(tmpdir(), "d1-columns-"));
try {
  const sql = [
    "SELECT id, title AS label, data, note FROM items WHERE id = ?",
    "SELECT title FROM flexible",
    "SELECT title || 'x' AS title FROM items",
    "SELECT title FROM items UNION SELECT title FROM flexible",
    "SELECT data FROM flexible LEFT JOIN items USING (title)",
    "SELECT title, title FROM items",
    "SELECT missing FROM items",
  ];
  const pool = sql.map(value => ({bytes: Buffer.from(value).toString("hex")}));
  const prepared = join(dir, "prepared.json");
  writeFileSync(prepared, JSON.stringify({snapshot: {ireps: [{pool}]}}));
  const helper = fileURLToPath(new URL("../../build/d1_columns.mjs", import.meta.url));
  const file = fileURLToPath(new URL("./migrations/0001.sql", import.meta.url));
  const contracts = JSON.parse(execFileSync(process.execPath, [helper, prepared], {
    input: JSON.stringify({DB: [file], OTHER: files}),
  }));
  assert.equal(contracts.length, 1);
  assert.deepEqual(contracts[0].arguments, ["DB", sql[0]]);
  assert.deepEqual(contracts[0].columns.map(c => [c.key, c.tag, c.nullable]), [
    ["id", 1, false], ["label", 2, false], ["data", 3, true], ["note", 2, true],
  ]);
} finally {
  rmSync(dir, {recursive: true});
}
console.log("D1 migration, column types, binding scope and general SQL fallback passed");
