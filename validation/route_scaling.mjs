// Drive the generated Rack adapter directly. Only the shared workload counts
// towards the instruction total, regardless of the number of extra routes.
import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join, resolve} from "node:path";
import {DatabaseSync} from "node:sqlite";
import {pathToFileURL} from "node:url";
import {stringOptions} from "./compile_options.mjs";
import {instrument, resetCounters} from "./instrument_wasm.mjs";
import {observeInstances} from "./observe_instances.mjs";

const release = resolve(process.argv[2]);
const extra = Number(process.argv[3]);
const {instantiate} = await import(pathToFileURL(join(release, "app.mjs")));
const bytes = await readFile(join(release, "app.wasm"));
const wasm = await WebAssembly.compile(instrument(bytes).wasm, stringOptions);
const db = new DatabaseSync(":memory:");
db.exec(await readFile(new URL("../examples/articles-api/migrations/0001_create_posts.sql", import.meta.url), "utf8"));
const DB = {prepare(sql) {
  const stmt = db.prepare(sql);
  function bound(params) {
    return {
      bind(...values) { return bound(values); },
      async first() { return stmt.get(...params) ?? null; },
      async run() {
        if (stmt.columns().length) return {success: true, results: stmt.all(...params)};
        const {changes, lastInsertRowid} = stmt.run(...params);
        return {success: true, results: [], meta: {changes, last_row_id: lastInsertRowid}};
      },
    };
  }
  return bound([]);
}};
let counters;
const restore = observeInstances({instance(instance) {
  assert.equal(counters, undefined, "Expected a shared instance");
  counters = instance.exports;
}});
const path = "/api/articles";
const newer = {slug: "island-notes", title: "Island notes"};
const old = {slug: "hello-chiburu", title: "Hello, Chiburu!"};
const summary = {slug: "spring-notes", title: '沖縄の"春"'};
const article = {...summary, body: "桜が咲きました。🍓"};
const known = {...newer, body: "A short note from Okinawa."};
const missing = {error: "not_found"};
const requests = [];
async function check(url, status, expected, method = "GET") {
  const body = method === "POST" ? new TextEncoder().encode(JSON.stringify(article)) : new Uint8Array();
  resetCounters(counters);
  const app = await instantiate(wasm, {databases: {DB}});
  const response = await app.fetch(new Request("https://blog.example.com" + url, {method}),
    {fields: {PATH_INFO: url, CONTENT_TYPE: "application/json"}, body});
  const text = await response.text();
  assert.equal(response.status, status, method + " " + url);
  assert.deepEqual(method === "HEAD" ? text : JSON.parse(text), expected);
  requests.push({url, method, status, headers: Array.from(response.headers), text,
    instructions: Number(counters.__chiburu_count_instructions.value)});
}
try {
  await instantiate(wasm);
  await check(path, 200, [newer, old]);
  await check(path + "/island-notes", 200, known);
  await check(path + "/unknown", 404, missing);
  await check("/unknown", 404, missing);
  await check(path, 201, article, "POST");
  await check(path + "/spring-notes", 200, article);
  await check(path, 200, [summary, newer, old]);
  await check(path, 409, {error: "slug_already_exists"}, "POST");
  await check(path, 200, "", "HEAD");
  await check(path, 200, [summary, newer, old]);
  const common = requests.splice(0);
  for (let i = 1; i <= extra; ++i) {
    const prefix = "/api/v" + i + "/articles/";
    await check(prefix + "island-notes", 200, known);
    await check(prefix + "unknown", 404, missing);
  }
  console.log(JSON.stringify({common, extra: requests,
    instructions: common.reduce((sum, r) => sum + r.instructions, 0)}));
} finally {
  restore();
  db.close();
}
