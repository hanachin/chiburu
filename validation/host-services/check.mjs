import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join} from "node:path";
import {pathToFileURL} from "node:url";
import {stringOptions} from "../compile_options.mjs";

const dir = process.argv[2];
const info = JSON.parse(await readFile(join(dir, "release.json")));
assert.deepEqual(info.host_operations, ["kv.get"]);
assert.equal(info.requires_jspi, true);
if (info.request_storage) assert.deepEqual(info.external_operations, ["kv.get"]);
const code = await readFile(join(dir, "app.mjs"), "utf8");
assert.doesNotMatch(code, /createCloudflareD1Service|accessIdentity|WIT row tag|databases/);
const {instantiate} = await import(pathToFileURL(join(dir, "app.mjs")));
const bytes = await readFile(join(dir, "app.wasm"));
const wasm = await WebAssembly.compile(bytes, stringOptions);
const app = await instantiate(wasm);
const request = () => new Request("https://example.com/theme");
async function check(reply, status, text) {
  const response = await reply;
  assert.equal(response.status, status);
  assert.equal(await response.text(), text);
}
const get = handler => app.fetch(request(), {bindings: {settings: {get: handler}}});
await check(get(async () => null), 404, "missing");
await check(get(async () => ""), 200, "");
await check(get(async () => { throw Error("storage unavailable"); }), 502, "unavailable");
await check(app.fetch(request(), {bindings: {}}), 502, "unavailable");

let reads = 0;
await check(app.fetch(new Request("https://example.com/repeat"), {
  bindings: {settings: {get: async () => String(++reads)}},
}), 200, "12");
assert.equal(reads, 2);

const pending = [];
const responses = Array.from({length: 8}, (_, i) => get(key => {
  assert.equal(key, "/theme");
  return new Promise(resolve => { pending[i] = resolve; });
}));
assert.equal(pending.length, responses.length);
for (let i = pending.length - 1; i >= 0; i--) {
  const text = "テーマ🌱".repeat(12) + i;
  pending[i](text);
  await check(responses[i], 200, text);
}

const custom = await instantiate(wasm, {services: {kv: {get(key) { return {ok: "custom" + key}; }}}});
await check(custom.fetch(request(), {bindings: {
  get settings() { throw Error("unexpected binding read"); },
}}), 200, "custom/theme");
console.log("KV: missing, empty, error, reverse completion and provider override passed");

if (process.argv.includes("--workerd")) {
  const {createRequire} = await import("node:module");
  const require = createRequire(new URL("../../examples/articles-api/package.json", import.meta.url));
  const {Miniflare, convertV4MiniflareOptions} = require("miniflare");
  const mf = new Miniflare(convertV4MiniflareOptions({
    host: "127.0.0.1", cf: false, compatibilityDate: "2026-10-30",
    compatibilityFlags: ["wasm_esm_integration_builtins"], kvNamespaces: ["SETTINGS"],
    modulesRoot: dir,
    modules: [
      {type: "ESModule", path: join(dir, "worker.mjs"), contents: `
        import wasm from "./app.wasm";
        import {instantiate} from "./app.mjs";
        const app = await instantiate(wasm);
        export default {fetch(request, env) {
          return app.fetch(request, {bindings: {settings: env.SETTINGS}});
        }};
      `},
      {type: "ESModule", path: join(dir, "app.mjs"), contents: code},
      {type: "CompiledWasm", path: join(dir, "app.wasm"), contents: new Uint8Array(bytes)},
    ],
  }));
  try {
    const kv = await mf.getKVNamespace("SETTINGS");
    await kv.put("/theme", "沖縄🌱");
    await check(mf.dispatchFetch(request().url), 200, "沖縄🌱");
    await check(mf.dispatchFetch("https://example.com/unknown"), 404, "missing");
    console.log("workerd: local Workers KV binding passed");
  } finally {
    await mf.dispose();
  }
}
