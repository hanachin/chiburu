import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import path from "node:path";
import {pathToFileURL} from "node:url";

const directory = path.resolve(process.argv[2]);
const asset = name => path.join(directory, name);
const manifest = JSON.parse(await readFile(asset("release.json")));
assert.equal(manifest.execution_backend, "static-aot");
assert.equal(manifest.returning_operations, undefined);

const {instantiate} = await import(pathToFileURL(asset("app.mjs")));
const writes = [];
const decoder = new TextDecoder();
const app = await instantiate(await readFile(asset("app.wasm")), {services: {stdio: {
  write(bytes) {
    writes.push(decoder.decode(bytes));
    return {ok: bytes.length};
  },
}}});
const result = await app.call({PATH_INFO: "/AbC"});
assert.equal(result.status, 200);
assert.equal(decoder.decode(result.body), "captured method");
assert.deepEqual(writes, ["before", "after"]);
console.log(JSON.stringify({backend: manifest.execution_backend, body: decoder.decode(result.body), writes}));
