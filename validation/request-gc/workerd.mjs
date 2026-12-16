// Dispatch distinct HTTP requests through the same local Worker isolate.
// The counters belong only to this test, never to a generated adapter.
import assert from "node:assert/strict";
import {mkdtemp, readFile, rm} from "node:fs/promises";
import {tmpdir} from "node:os";
import {startArticlesAPI} from "../../examples/articles-api/local.mjs";
import {createRequire} from "node:module";
import {join, resolve} from "node:path";

const dir = resolve(process.argv[2]);
const require = createRequire(new URL("../../examples/articles-api/package.json", import.meta.url));
const {Miniflare} = require("miniflare");
const modules = {
  "worker.mjs": {type: "esm", contents: `
    import wasm from "./app.wasm";
    import {instantiate} from "./app.mjs";
    let instances = 0, active = 0, peak = 0, isolate;
    WebAssembly.Instance = new Proxy(WebAssembly.Instance, {
      construct(target, args) {
        if (args[0] === wasm) instances++;
        return Reflect.construct(target, args);
      }
    });
    export default { async fetch(request) {
      isolate ??= crypto.randomUUID();
      const key = new URL(request.url).searchParams.get("key");
      const DB = {prepare() { return {async run() {
        peak = Math.max(peak, ++active);
        await new Promise(resolve => setTimeout(resolve, 30));
        active--;
        return {success: true, results: [{slug: key, title: "沖縄 " + key}], meta: {changes: 0}};
      }}; }};
      const app = await instantiate(wasm, {databases: {DB}});
      const result = await app.fetch(request);
      return Response.json({isolate, instances, peak, value: await result.json()});
    }};
  `},
  "app.mjs": {type: "esm", contents: await readFile(join(dir, "app.mjs"), "utf8")},
  "app.wasm": {type: "wasm", contents: new Uint8Array(await readFile(join(dir, "app.wasm")))},
};
const mf = new Miniflare({host: "127.0.0.1", cf: false, workers: [{config: {
  compatibilityFlags: ["wasm_esm_integration_builtins"],
  name: "articles-gc", compatibilityDate: "2026-10-30",
  manifest: {mainModule: "worker.mjs", modulesRoot: dir, modules},
}}]});
try {
  const send = async key => {
    const response = await mf.dispatchFetch("https://blog.example/api/articles?key=" + key);
    assert.equal(response.status, 200);
    const {instances, isolate, value, peak} = await response.json();
    assert.deepEqual(value, [{slug: key, title: "沖縄 " + key}]);
    assert.equal(instances, 1);
    return {isolate, peak};
  };
  const first = await send("first");
  const batch = await Promise.all(Array.from({length: 16}, (_, i) => send("post-" + i)));
  assert.ok(batch.every(r => r.isolate === first.isolate));
  const peak = (await send("last")).peak;
  assert.ok(peak > 1, "HTTP requests did not overlap");
  console.log("workerd: 18 HTTP requests, 1 instance, peak concurrency " + peak);
} finally {
  await mf.dispose();
}

// Exercise the unmodified Worker and D1 binding as well. Distinct slugs
// check both the response delivered to each caller and the stored rows.
const persistencePath = await mkdtemp(join(tmpdir(), "chiburu-request-db-"));
let server;
try {
  server = await startArticlesAPI({persistencePath, releaseDirectory: dir});
  const collection = new URL("/api/articles", server.url);
  const rows = Array.from({length: 24}, (_, i) => ({
    slug: "post-" + i, title: "沖縄 " + i, body: "🍓".repeat(i % 2 ? 1900 : 12) + i,
  }));
  await Promise.all(rows.map(async row => {
    const response = await fetch(collection, {
      method: "POST", headers: {"content-type": "application/json"}, body: JSON.stringify(row),
    });
    assert.equal(response.status, 201);
    assert.equal(response.headers.get("location"), collection.pathname + "/" + row.slug);
    assert.deepEqual(await response.json(), row);
  }));
  await Promise.all(rows.reverse().map(async row => {
    const response = await fetch(collection.href + "/" + row.slug);
    assert.equal(response.status, 200);
    assert.deepEqual(await response.json(), row);
  }));
  console.log("workerd and local D1: 24 concurrent writes and 24 subsequent reads passed");
} finally {
  await server?.close();
  await rm(persistencePath, {recursive: true, force: true});
}
