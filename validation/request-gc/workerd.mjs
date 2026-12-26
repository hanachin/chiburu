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
  "observe.mjs": {type: "esm", contents: `
    import wasm from "./build/static/release/app.wasm";
    export let instances = 0, states = 0;
    const seen = new WeakSet();
    WebAssembly.Instance = new Proxy(WebAssembly.Instance, {
      construct(target, args) {
        const instance = Reflect.construct(target, args);
        if (args[0] !== wasm) return instance;
        instances++;
        return {exports: {...instance.exports, new_ruby_state() {
          const state = instance.exports.new_ruby_state();
          if (seen.has(state)) throw Error("RubyState reused");
          seen.add(state);
          states++;
          return state;
        }}};
      }
    });
  `},
  "test.mjs": {type: "esm", contents: `
    // Install the observer before evaluating the example's actual entry point.
    import {instances, states} from "./observe.mjs";
    import worker from "./worker.mjs";
    let active = 0, peak = 0, isolate;
    if (instances !== 1 || states !== 0) throw Error("expected only the shared instance at startup");
    export default { async fetch(request) {
      isolate ??= crypto.randomUUID();
      const key = new URL(request.url).searchParams.get("key");
      const DB = {prepare() { return {async run() {
        peak = Math.max(peak, ++active);
        await new Promise(resolve => setTimeout(resolve, 30));
        active--;
        return {success: true, results: [{slug: key, title: "沖縄 " + key}], meta: {changes: 0}};
      }}; }};
      const result = await worker.fetch(request, {DB});
      return Response.json({isolate, instances, states, peak, value: await result.json()});
    }};
  `},
  "same-origin.mjs": {type: "esm", contents: await readFile(new URL("../../examples/articles-api/same-origin.mjs", import.meta.url), "utf8")},
  "worker.mjs": {type: "esm", contents: await readFile(new URL("../../examples/articles-api/worker.mjs", import.meta.url), "utf8")},
  "build/static/release/app.mjs": {type: "esm", contents: await readFile(join(dir, "app.mjs"), "utf8")},
  "build/static/release/app.wasm": {type: "wasm", contents: new Uint8Array(await readFile(join(dir, "app.wasm")))},
};
const mf = new Miniflare({host: "127.0.0.1", cf: false, workers: [{config: {
  compatibilityFlags: ["wasm_esm_integration_builtins"],
  name: "articles-gc", compatibilityDate: "2026-10-30",
  manifest: {mainModule: "test.mjs", modulesRoot: dir, modules},
}}]});
try {
  const send = async key => {
    const response = await mf.dispatchFetch("https://blog.example/api/articles?key=" + key);
    assert.equal(response.status, 200);
    const {instances, isolate, states, value, peak} = await response.json();
    assert.deepEqual(value, [{slug: key, title: "沖縄 " + key}]);
    assert.equal(instances, 1);
    return {isolate, peak, states};
  };
  const first = await send("first");
  assert.equal(first.states, 1);
  const batch = await Promise.all(Array.from({length: 16}, (_, i) => send("post-" + i)));
  assert.ok(batch.every(r => r.isolate === first.isolate));
  const {peak, states, isolate} = await send("last");
  assert.equal(isolate, first.isolate);
  assert.equal(states, 18);
  assert.ok(peak > 1, "HTTP requests did not overlap");
  console.log("workerd: 1 instance before fetch, 18 requests, 18 Ruby states, peak concurrency " + peak);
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
