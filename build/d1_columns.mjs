// Query SQLite for column origins without executing application queries.
// Only project direct columns from one STRICT table. A join can introduce
// NULL even for NOT NULL columns, and expressions can change storage class.
import {DatabaseSync} from "node:sqlite";
import {readFileSync} from "node:fs";

// Use the same tag assignments as the Host writer and Wasm decoder.
const catalog = JSON.parse(readFileSync(new URL("../src/contracts/external_services.json", import.meta.url), "utf8"));
const operation = catalog.operations.find(op => op.class === "Cloudflare::D1" && op.name === "execute");
const {payloads, variants} = operation.result.args[0].fields.rows.row_map;
function tagFor(kind) {
  const index = payloads.findIndex(p => p.kind === kind);
  const tag = variants.indexOf(index);
  if (index < 0 || tag < 0) throw new Error(`Missing D1 row variant for ${kind}`);
  return tag;
}
const tags = new Map([
  ["INTEGER", tagFor("s64")], ["INT", tagFor("s64")], ["TEXT", tagFor("string")], ["BLOB", tagFor("bytes")],
]);

function projection(db, sql) {
  if (!/^\s*SELECT\s+([a-z_]\w*(?:\s+AS\s+[a-z_]\w*)?\s*,\s*)*[a-z_]\w*(?:\s+AS\s+[a-z_]\w*)?\s+FROM\s+[a-z_]\w*\s*(?:(?:WHERE|ORDER\s+BY|LIMIT)\b[^;]*)?;?\s*$/i.test(sql)
      || /\b(?:JOIN|UNION|INTERSECT|EXCEPT)\b/i.test(sql)) return;
  let columns;
  try {
    columns = db.prepare(sql).columns();
  } catch {
    // D1 can provide functions absent from the build host.
    return;
  }
  if (!columns.length || columns.length > 64 || new Set(columns.map(c => c.name)).size !== columns.length) return;
  const table = columns[0].table;
  if (!table || columns.some(c => c.database !== "main" || c.table !== table || !c.column)) return;
  const info = db.prepare("SELECT strict FROM pragma_table_list WHERE schema='main' AND type='table' AND name=?").get(table);
  if (!info?.strict) return;
  const fields = new Map(db.prepare("SELECT * FROM pragma_table_xinfo(?, 'main')").all(table).map(c => [c.name, c]));
  const result = [];
  for (const {name, column} of columns) {
    const source = fields.get(column);
    const tag = tags.get(source?.type.toUpperCase());
    if (!tag || source.hidden || !/^[a-z_]\w*$/i.test(name)) return;
    result.push({key: name, tag, nullable: !source.notnull && !source.pk});
  }
  return result;
}

const input = JSON.parse(readFileSync(0, "utf8"));
const [bindings, pools] = process.argv[3] === "--pools" ? input :
  [input, Object.values(JSON.parse(readFileSync(process.argv[2], "utf8")).snapshot.ireps).map(r => r.pool)];
const queries = new Set();
for (const pool of pools) {
  for (const literal of pool ?? []) {
    if (typeof literal?.bytes !== "string") continue;
    const sql = Buffer.from(literal.bytes, "hex").toString("utf8");
    if (/^\s*SELECT\b/i.test(sql)) queries.add(sql);
  }
}
const contracts = [];
for (const [name, files] of Object.entries(bindings)) {
  const db = new DatabaseSync(":memory:");
  try {
    for (const file of files) db.exec(readFileSync(file, "utf8"));
    for (const sql of queries) {
      const columns = projection(db, sql);
      if (columns) contracts.push({owner: operation.class, operation: operation.name, field: "rows",
        arguments: [name, sql], columns});
    }
  } finally {
    db.close();
  }
}
process.stdout.write(JSON.stringify(contracts));
