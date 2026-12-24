import {encode} from "../compiler/ruby/host/codec.mjs";
import {bindText} from "../build/request_text.mjs";
import {rowPlan} from "../build/external_services.mjs";
import {rowWriter} from "../build/request_rows.mjs";
import {stringOptions} from "./compile_options.mjs";
import {strict as assert} from "node:assert";
import {readFile} from "node:fs/promises";
import {DatabaseSync} from "node:sqlite";
import {join} from "node:path";
import {pathToFileURL} from "node:url";

const contract = JSON.parse(await readFile(new URL("../src/contracts/external_services.json", import.meta.url)));
const operation = contract.operations.find(op => op.interface === "d1" && op.name === "execute");
const result = operation.result.args[0];
const writeRows = rowWriter(rowPlan(result.fields.rows.row_map, true));

// Check the actual frame. Every list starts with a fresh layout. A tag
// change must resend the key even when its name and position are unchanged.
const list = result.fields.rows;
const row = (text, kind = 2) => ({columns: [{name: "v", kind, integer: 0n, text, bytes: new Uint8Array()}]});
const transfer = rows => encode(list, rows, undefined, undefined, undefined, writeRows);
assert.deepEqual(transfer([row("A")]), encode(list, [row("A")]));
const rows = [row("A"), row("B"), row("unused", 0)];
assert.deepEqual(transfer(rows), Uint8Array.of(
  3, 0, 0, 0,                                      // row count
  1, 0, 0, 0, 1, 0, 0, 0, 118, 2, 1, 0, 0, 0, 65, // "v", text, "A"
  255, 255, 255, 255, 1, 0, 0, 0, 66,             // same layout, "B"
  1, 0, 0, 0, 1, 0, 0, 0, 118, 0,                 // "v", nil, no payload
));

// Charge the full public WIT width, including a repeated key held by reference.
const name = "長い列名".repeat(6);
const blob = n => ({name, kind: 3, integer: 0n, text: "", bytes: new Uint8Array(n)});
const data = n => ({rows: [
  {columns: [blob(13)]}, {columns: [blob(n)]}, {columns: []}, {columns: []},
], changes: 0n, "last-row-id": 0n});
const max = 1048576 - encode(result, data(0)).length;
for (const fields of [() => undefined, () => bindText({}, {}).fields()]) {
  const pack = (n, writer) => encode(result, data(n), fields(), undefined, undefined, writer);
  assert.ok(pack(max, writeRows).length < pack(max).length);
  for (const writer of [undefined, writeRows]) {
    assert.throws(() => pack(max + 1, writer), /WIT frame limit/);
  }
}

const release = process.argv[2];
const {instantiate} = await import(pathToFileURL(join(release, "app.mjs")));
const wasm = await WebAssembly.compile(await readFile(join(release, "app.wasm")), stringOptions);
const imports = WebAssembly.Module.imports(wasm);
const text = imports.filter(item => item.module === "chiburu:text/v2");
const internal = new Set(["chiburu:text/v2", "chiburu:frame/v1", "chiburu:bridge/v1"]);
const services = imports.filter(item => !internal.has(item.module));
const shared = WebAssembly.Module.exports(wasm).some(e => e.name === "new_ruby_state");
assert.deepEqual(services.map(item => item.name), ["execute"]);
assert.equal(services[0].module, operation.module);
if (shared) {
  const bridge = imports.filter(i => i.module === "chiburu:bridge/v1");
  assert.ok(bridge.some(i => i.name === "fetch-body"));
  assert.equal(bridge.some(i => i.name !== "fetch-body"), !process.argv.includes("--d1-only"));
}
assert.deepEqual(text.map(item => item.name), shared || process.argv.includes("--d1-only") ? [] : [
  "size", "write", "response-body", "characters", "decode-ref", "borrow-ref", "spill-ref", "response-ref", "decode",
]);

function databaseAdapter(firstTitle) {
  const db = new DatabaseSync(":memory:");
  db.exec("CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT)");
  db.prepare("INSERT INTO notes VALUES (1, ?), (2, 'second')").run(firstTitle);
  const calls = [];
  return {
    calls,
    close() { db.close(); },
    binding: {
      prepare(sql) {
        calls.push(["prepare", sql]);
        const statement = db.prepare(sql);
        function bound(params) {
          return {
            bind(...values) {
              calls.push(["bind", values]);
              return bound(values);
            },
            async first() {
              calls.push(["first", params]);
              await Promise.resolve();
              return statement.get(...params) ?? null;
            },
            async run() {
              calls.push(["run", params]);
              await Promise.resolve();
              if (sql.startsWith("SELECT ")) {
                return {success: true, results: statement.all(...params)};
              }
              const result = statement.run(...params);
              return {success: true, results: [], meta: {
                changes: result.changes, last_row_id: result.lastInsertRowid,
              }};
            },
          };
        }
        return bound([]);
      },
    },
  };
}

let passed = 0;
async function call(app, path, query = "", body = "") {
  const response = await app.call({PATH_INFO: path, QUERY_STRING: query}, {body});
  passed++;
  return [response.status, new TextDecoder().decode(response.body)];
}

const left = databaseAdapter("沖縄");
const right = databaseAdapter("another database");
const nullable = databaseAdapter(null);
try {
  const app = await instantiate(wasm, {databases: {DB: left.binding}});
  const other = await instantiate(wasm, {databases: {DB: right.binding}});
  assert.deepEqual(await call(app, "/planned", "1"), [204, ""]);
  assert.deepEqual(left.calls, []);
  const responses = await Promise.all([call(app, "/first", "1"), call(other, "/first", "1")]);
  assert.deepEqual(responses, [[200, "沖縄:1"], [200, "another database:1"]]);
  const absence = await call(app, "/first", "999");
  assert.deepEqual(absence, [404, "missing"]);
  const reuse = await call(app, "/reuse", "1");
  assert.deepEqual(reuse, [200, "沖縄|second"]);
  assert.deepEqual(left.calls.filter(call => call[0] === "first").map(call => call[1]), [
    ["1"], ["999"], ["1"], ["2"],
  ]);

  assert.deepEqual(await call(app, "/write", "", "new note"), [201, "1:3"]);
  assert.deepEqual(await call(app, "/first", "3"), [200, "new note:3"]);
  const list = await call(app, "/list");
  assert.deepEqual(list, [200, "沖縄|second|new note"]);
  assert.deepEqual(await call(app, "/error"), [502, "database error"]);
  const missing = await instantiate(wasm, {databases: {}});
  assert.deepEqual(await call(missing, "/error"), [502, "database error"]);
  assert.deepEqual(left.calls.map(call => call[0]), [
    "prepare", "bind", "first", "prepare", "bind", "first",
    "prepare", "bind", "first", "prepare", "bind", "first",
    "prepare", "bind", "run", "prepare", "bind", "first",
    "prepare", "run", "prepare",
  ]);
  assert.deepEqual(await call(app, "/encodings"), [200, "UTF-8:ASCII-8BIT:true"]);
  assert.deepEqual(await call(app, "/copy", "1"), [200, "1:沖縄:true:kept"]);
  assert.deepEqual(await call(app, "/copy", "2"), [200, "2:second:true:kept"]);
  assert.deepEqual(await call(app, "/copy", "999"), [404, "missing"]);
  assert.deepEqual(await call(app, "/models", "2"), [200, "沖縄|selected|new note"]);
  assert.deepEqual(await call(app, "/models", "999"), [200, "沖縄|second|new note"]);
  assert.deepEqual(await call(other, "/models", "1"), [200, "selected|second"]);
  const withNull = await instantiate(wasm, {databases: {DB: nullable.binding}});
  assert.deepEqual(await call(withNull, "/models", "2"), [200, "|selected"]);
  assert.deepEqual(await call(withNull, "/models", "1"), [200, "selected|second"]);
  const custom = rows => instantiate(wasm, {
    asyncHost: true,
    get databases() { throw Error("overridden D1 must not access default databases"); },
    services: {d1: {execute: async () => ({ok: {rows, changes: 0n, "last-row-id": 0n}})}},
  });
  const cell = (name, text) => ({name, text, kind: 2, integer: 0n, bytes: new Uint8Array()});
  const titles = [cell("title", "old"), cell("title", "new")];
  const replacement = await custom([{columns: titles}, {columns: []}, {columns: titles}]);
  assert.deepEqual(await call(replacement, "/list"), [200, "new||new"]);
  const bad = await custom([{columns: titles}, {columns: [
    {...cell("unused", "x"), integer: 1n << 61n}, cell("title", "bad"),
  ]}]);
  assert.deepEqual(await call(bad, "/error"), [502, "database error"]);
  const alternate = await instantiate(wasm, {databases: {DB: {prepare() {
    return {async run() {return {success: true, results: [
      {title: "a", spare: null}, {title: "b", spare: null}, {spare: [1, 2], title: "c"},
      {spare: [0], title: "d"}, {spare: 1}, {title: null}, {title: "e"},
    ]}; }};
  }}}});
  assert.deepEqual(await call(alternate, "/list"), [200, "a|b|c|d|||e"]);
  console.log(JSON.stringify({passed, imports, sqlite_calls: left.calls, isolation: true}));
} finally {
  left.close();
  right.close();
  nullable.close();
}
