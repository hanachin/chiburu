import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {createRequire} from "node:module";
import {join, resolve} from "node:path";

const dir = resolve(process.argv[2]);
const require = createRequire(new URL("../../examples/sinatra-blog/package.json", import.meta.url));
const {Miniflare} = require("miniflare");
const modules = {
  "worker.mjs": {type: "esm", contents: `
    import wasm from "./app.wasm";
    import {instantiate} from "./app.mjs";
    export default {async fetch(request) { return (await instantiate(wasm)).fetch(request); }};
  `},
  "app.mjs": {type: "esm", contents: await readFile(join(dir, "app.mjs"), "utf8")},
  "app.wasm": {type: "wasm", contents: new Uint8Array(await readFile(join(dir, "app.wasm")))},
};
const mf = new Miniflare({host: "127.0.0.1", cf: false, workers: [{config: {
  name: "rack-http", compatibilityDate: "2026-10-30",
  compatibilityFlags: ["wasm_esm_integration_builtins"],
  manifest: {mainModule: "worker.mjs", modulesRoot: dir, modules},
}}]});
try {
  const send = (path, headers = {}) => mf.dispatchFetch("https://example.test" + path, {headers});
  if (process.argv.includes("--computed")) {
    const headers = {"x-foo": "old"};
    assert.equal(await (await send("/alias?X_FOO", headers)).text(), "changed");
    assert.equal(await (await send("/value?X_FOO", headers)).text(), "old");
    assert.equal(await (await send("/value?X_FOO")).text(), "absent");
    assert.equal(await (await send("/store?X_FOO", headers)).text(), "new/new-deleted");
    console.log("Computed Rack header checks passed in workerd");
  } else {
    const fresh = await send("/conditional", {"if-none-match": '"v1"', "x-unlisted": "ignore"});
    assert.equal(fresh.status, 304);
    assert.equal(await fresh.text(), "");
    const changed = await send("/conditional", {"if-none-match": '"v2"'});
    assert.equal(changed.status, 200);
    assert.equal(await changed.text(), "ok");
    if (process.argv.includes("--conditional-get")) {
      console.log("Rack::ConditionalGet returned 304 and 200 in workerd");
    } else {
      assert.equal(await (await send("/", {"accept-language": "ja"})).text(), "ja");
      const headers = (await send("/cookies")).headers;
      assert.deepEqual(headers.getSetCookie(), ["a=1; Expires=Wed, 21 Oct 2037 07:28:00 GMT", "b=2"]);
      assert.equal(headers.get("x-single"), "ok");
      assert.deepEqual((await send("/values", {"x-values": "a=1|b=2"})).headers.getSetCookie(), ["a=1", "b=2"]);
      console.log("Rack HTTP header checks passed in workerd");
    }
  }
} finally {
  await mf.dispose();
}
