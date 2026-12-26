import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join} from "node:path";
import {pathToFileURL} from "node:url";
import {stringOptions} from "../compile_options.mjs";

const dir = process.argv[2];
const {instantiate} = await import(pathToFileURL(join(dir, "app.mjs")));
const wasm = await WebAssembly.compile(await readFile(join(dir, "app.wasm")), stringOptions);
let rows = [];
const DB = {prepare() { return {
  bind() { return this; },
  async first() { return rows[0] ?? null; },
  async run() { return {success: true, results: rows}; },
}; }};
const app = await instantiate(wasm, {databases: {DB}});
const call = (path, instance = app) => instance.call({REQUEST_METHOD: "GET", PATH_INFO: path});
async function check(path, status, text) {
  const result = await call(path);
  assert.equal(result.status, status);
  assert.equal(new TextDecoder().decode(result.body), text);
}
if (process.argv.includes("--retag")) {
  rows = [{title: "沖縄"}];
  await check("/", 200, "UTF-8");
  await check("/binary", 200, "ASCII-8BIT");
  await check("/", 200, "UTF-8");
  process.exit(0);
}
if (process.argv.includes("--mutable")) {
  rows = [{title: "original"}];
  await check("/", 200, "ASCII-8BIT");
  process.exit(0);
}

await check("/", 404, "missing");
await check("/list", 200, "UTF-8:");
rows = [{id: 7, label: "沖縄", data: new Uint8Array([0xff]), note: null}];
await check("/", 200, "7:UTF-8:ASCII-8BIT:nil");
rows = [{id: 8, label: "abc", data: null, note: "ok"}];
await check("/", 200, "8:UTF-8:nil:ok");
rows = [{title: "沖縄"}, {title: "🍓"}, {title: "a"}];
await check("/list", 200, "UTF-8:沖縄🍓a");
for (const bad of [{}, {other: "a"}, {title: null}, {title: 1}, {title: [65]}, {title: "x", extra: "y"}]) {
  rows = [{title: "ok"}, bad];
  await assert.rejects(call("/list"), /uncaught Guest exception at typed entry/);
}
for (const bad of [
  {id: 7, label: "ok", data: "wrong", note: null},
  {id: 7, label: null, data: null, note: null},
  {label: "ok", id: 7, data: null, note: null},
]) {
  rows = [bad];
  await assert.rejects(call("/"), /uncaught Guest exception at typed entry/);
}
rows = [{title: "next"}];
await check("/list", 200, "UTF-8:next");

// The public WIT service override must obey the same contract as the built-in provider.
const columns = [{name: "title", kind: 3, integer: 0n, text: "", bytes: new Uint8Array([97])}];
const external = await instantiate(wasm, {
  services: {d1: {execute: async () => ({ok: {rows: [{columns}], changes: 0n, "last-row-id": 0n}})}},
});
await assert.rejects(call("/list", external), /uncaught Guest exception at typed entry/);
