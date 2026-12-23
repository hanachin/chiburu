import {stringOptions} from "./compile_options.mjs";
import {strict as assert} from "node:assert";
import {readFile} from "node:fs/promises";
import {DatabaseSync} from "node:sqlite";
import {join} from "node:path";
import {pathToFileURL} from "node:url";

const release = process.argv[2];
const {instantiate} = await import(pathToFileURL(join(release, "app.mjs")));
const wasm = await WebAssembly.compile(await readFile(join(release, "app.wasm")), stringOptions);
const imports = WebAssembly.Module.imports(wasm);
const text = imports.filter(item => item.module === "chiburu:text/v2");
const internal = new Set(["chiburu:text/v2", "chiburu:frame/v1", "chiburu:bridge/v1"]);
const services = imports.filter(item => !internal.has(item.module));
const shared = WebAssembly.Module.exports(wasm).some(e => e.name === "new_ruby_state");
assert.deepEqual(services.map(item => item.name), ["execute"]);
assert.match(services[0].module, /^chiburu:cloudflare\/d1@/);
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

async function call(app, path, query = "", body = "") {
  const response = await app.call({PATH_INFO: path, QUERY_STRING: query}, {body});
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
  assert.deepEqual(await call(app, "/copy", "1"), [200, "1:沖縄:true:kept"]);
  assert.deepEqual(await call(app, "/copy", "2"), [200, "2:second:true:kept"]);
  assert.deepEqual(await call(app, "/copy", "999"), [404, "missing"]);
  assert.deepEqual(await call(app, "/models", "2"), [200, "沖縄|selected|new note"]);
  assert.deepEqual(await call(app, "/models", "999"), [200, "沖縄|second|new note"]);
  assert.deepEqual(await call(other, "/models", "1"), [200, "selected|second"]);
  const withNull = await instantiate(wasm, {databases: {DB: nullable.binding}});
  assert.deepEqual(await call(withNull, "/models", "2"), [200, "|selected"]);
  assert.deepEqual(await call(withNull, "/models", "1"), [200, "selected|second"]);
  console.log(JSON.stringify({passed: 18, imports, sqlite_calls: left.calls, isolation: true}));
} finally {
  left.close();
  right.close();
  nullable.close();
}
