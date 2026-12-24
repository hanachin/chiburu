import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join} from "node:path";
import {pathToFileURL} from "node:url";
import {stringOptions} from "../compile_options.mjs";
import {rowPlan} from "../../build/external_services.mjs";
import {rowWriter} from "../../build/request_rows.mjs";
import {encode} from "../../compiler/ruby/host/codec.mjs";

const dir = process.argv[2];
const code = await readFile(join(dir, "app.mjs"), "utf8");
assert.doesNotMatch(code, /createCloudflareD1Service|databases/);
const {instantiate} = await import(pathToFileURL(join(dir, "app.mjs")));
const wasm = await WebAssembly.compile(await readFile(join(dir, "app.wasm")), stringOptions);
const attribute = (label, format, content = "inactive") => ({label, format, enabled: true, content, count: 17n});
const person = name => ({attributes: [
  attribute("name", 0, "first"), attribute("name", 0, name), attribute("active", 1), attribute("count", 3),
]});
function search(prefix, path) {
  const results = [person(prefix + "一"), person(prefix + "二"), {attributes: [attribute("name", 2)]}];
  if (path === "/bad") results[1].attributes[2].count = "wrong";
  if (path === "/extra") results[1].attributes[0].extra = true;
  if (path === "/tag") results[1].attributes[0].format = 4;
  if (path === "/single") {
    results.length = 1;
    results[0].attributes[0].format = 4;
  }
  return {results, cursors: ["next", "last"]};
}
const messages = prefix => ["hello", "world"].map(value => ({labels: [{language: "en", value: prefix + value}]}));
const directory = {search: path => search("A", path), messages: () => messages("B")};
function call(app, path) {
  return app.fetch(new Request("https://example.com" + path), {bindings: {directory}});
}
async function check(response, status, value) {
  assert.equal(response.status, status);
  assert.equal(await response.text(), value);
}

// One linked Wasm module, two row formats and independent per-operation overrides.
const apps = await Promise.all([{}, {search: () => ({ok: search("X")})},
  {messages: () => ({ok: messages("Y")})}, {search: () => ({ok: search("X")}), messages: () => ({ok: messages("Y")})},
].map(operations => instantiate(wasm, {services: {directory: operations}})));
await Promise.all(apps.map(async (app, i) => {
  const a = i & 1 ? "X" : "A", b = i & 2 ? "Y" : "B";
  await check(await call(app, "/"), 200, a + "一:" + a + "二:true:17:::" + b + "hello:" + b + "world");
  await check(await call(app, "/edit"), 200, "changed:" + b + "world");
}));
for (const path of ["/bad", "/extra", "/tag", "/single"]) await check(await call(apps[0], path), 502, "unavailable");

const invalid = await instantiate(wasm, {services: {directory: {search: () => ({ok: search("X", "/tag")})}}});
await check(await call(invalid, "/"), 502, "unavailable");

// Even inactive variable-width fields must count against the public budget.
const ops = JSON.parse(await readFile(join(dir, "../compiled/external-operations.json")));
const result = ops.find(op => op.name === "search").result.args[0];
const writer = rowWriter(rowPlan(result.fields.results.row_map, false));
const page = search("test"), cell = page.results[1].attributes[2];
cell.content = "";
cell.content = "x".repeat(1048576 - encode(result, page).length);
for (const fn of [writer, undefined]) {
  const frame = () => encode(result, page, undefined, undefined, undefined, fn);
  assert.equal(frame().length < 1048576, !!fn);
  cell.content += "x";
  assert.throws(frame, /WIT frame limit/);
  cell.content = cell.content.slice(1);
}
console.log("Directory: tagged and untagged Hash rows, per-operation overrides and full WIT budgets passed");
