import fs from "node:fs/promises";
import assert from "node:assert/strict";
import path from "node:path";
import {pathToFileURL} from "node:url";
import {verify} from "./check.mjs";

const [aot, returning, casesFile, oracleFile] = process.argv.slice(2);
const asset = (dir, name) => path.resolve(dir, name);
const json = file => fs.readFile(file, "utf8").then(JSON.parse);
const load = (dir, name) => import(pathToFileURL(asset(dir, name)));
const manifest = await json(asset(returning, "release.json"));
assert.equal(manifest.execution_backend, "aot-with-vm");
assert.equal(manifest.returning_operation, "uri.decode-component");
assert.equal(manifest.request_replay, false);
const aotBytes = await fs.readFile(asset(aot, "app.wasm"));
const mixedBytes = await fs.readFile(asset(returning, "app.wasm"));
const time = manifest.returning_operations?.find(op => op.operation === "vm-time.strftime");
if (!time) assert.deepEqual(mixedBytes, aotBytes);
const [primary, aotAPI, returningAPI, cases, oracle] = await Promise.all([
  WebAssembly.compile(aotBytes), load(aot, "app.mjs"), load(returning, "app.mjs"),
  json(casesFile), json(oracleFile),
]);
let full, timeVM;
console.log(JSON.stringify(await verify({
  cases, oracle, primary, ...(time && {primaryReturning: await WebAssembly.compile(mixedBytes)}),
  instantiateAOT: aotAPI.instantiate,
  instantiateReturning: returningAPI.instantiate,
  async instantiateURI(...args) { return (await load(returning, "uri-vm/app.mjs")).instantiate(...args); },
  loadFullVM() {
    return full ??= fs.readFile(asset(returning, manifest.uri_vm_path)).then(WebAssembly.compile);
  },
  ...(time && {loadTimeVM() {
    return timeVM ??= fs.readFile(asset(returning, time.path)).then(WebAssembly.compile);
  }}),
})));
