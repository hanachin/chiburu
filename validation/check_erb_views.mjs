import {stringOptions} from "./compile_options.mjs";
import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join} from "node:path";
import {pathToFileURL} from "node:url";

const dir = process.argv[2];
const wasm = await WebAssembly.compile(await readFile(join(dir, "app.wasm")), stringOptions);
const {instantiate} = await import(pathToFileURL(join(dir, "app.mjs")));
const chunks = [];
for await (const chunk of process.stdin) chunks.push(chunk);
const cases = JSON.parse(Buffer.concat(chunks));
const rack = await instantiate(wasm);
for (const {path, text, status, html, type = "text/html"} of cases) {
  const header = Array.isArray(text) ? Uint8Array.from(text) : text;
  const response = await rack.call({REQUEST_METHOD: "GET", PATH_INFO: path, HTTP_X_PREVIEW_TEXT: header});
  assert.equal(response.status, status, path);
  assert.equal(response.headers["content-type"], type, path);
  assert.deepEqual(Buffer.from(response.body), Buffer.from(html), path);
}
console.log(`${cases.length} view responses matched expected HTML byte-for-byte`);
