import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join} from "node:path";
import {pathToFileURL} from "node:url";

const dir = process.argv[2];
const info = JSON.parse(await readFile(join(dir, "release.json")));
assert.deepEqual(info.host_operations.slice().sort(), ["d1.execute", "kv.get"]);
const {instantiate} = await import(pathToFileURL(join(dir, "app.mjs")));
const app = await instantiate(await readFile(join(dir, "app.wasm")));
const waiting = [], queries = [];
const call = id => app.fetch(new Request("https://example.com/"), {bindings: {
  settings: {get(key) {
    assert.equal(key, "featured");
    const {promise, resolve, reject} = Promise.withResolvers();
    waiting[id] = {resolve, reject};
    return promise;
  }},
  databases: {DB: {prepare(sql) {
    assert.equal(sql, "SELECT title FROM posts WHERE slug = ?");
    return {bind(slug) {
      assert.equal(slug, "post-" + id);
      return {first() {
        const {promise, resolve, reject} = Promise.withResolvers();
        queries[id] = {resolve, reject};
        return promise;
      }};
    }};
  }}},
}});
const pending = Array.from({length: 6}, (_, i) => call(i));
assert.equal(waiting.length, 6);
waiting[5].resolve(null);
waiting[4].reject(Error("KV failed"));
for (let id = 3; id >= 0; --id) waiting[id].resolve("post-" + id);
await new Promise(resolve => setImmediate(resolve));
assert.equal(queries.length, 4);
queries[0].resolve({title: "沖縄"});
queries[1].resolve({title: "東京"});
queries[2].resolve(null);
queries[3].reject(Error("D1 failed"));
const responses = await Promise.all(pending.map(async reply => {
  const response = await reply;
  return [response.status, await response.text()];
}));
assert.deepEqual(responses, [
  [200, "沖縄"], [200, "東京"], [404, "missing"], [502, "unavailable"],
  [502, "unavailable"], [404, "unset"],
]);
console.log("KV followed by D1: isolated bindings, early exits and failures passed");
