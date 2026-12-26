// Call the compiled Rack application directly. The example Worker's
// same-origin check rejects some of these requests before invoking Wasm.
import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join} from "node:path";
import {pathToFileURL} from "node:url";

const release = process.argv[2];
const {instantiate} = await import(pathToFileURL(join(release, "app.mjs")));
const services = {stdio: {write(bytes) { return {ok: bytes.length}; }}};
const app = await instantiate(await readFile(join(release, "app.wasm")), {services});
const DB = {prepare() { return {async run() { return {success: true, results: []}; }}; }};
const url = "https://app.example/api/articles";
const foreign = "https://other.example/";
const cases = [
  [{}, 200],
  [{referer: url + "?q=%26#s"}, 200],
  [{referer: foreign}, 403],
  [{referer: "https://[foo"}, 403],
  [{referer: "file://localhost/path"}, 403],
  [{referer: "/relative"}, 200],
  [{referer: "ftp://user@app.example/pub/a"}, 200],
  [{referer: foreign, "x-requested-with": "XMLHttpRequest"}, 200],
  [{"sec-fetch-site": "cross-site"}, 403],
  [{referer: url}, 200],
];
for (const [headers, expected] of cases) {
  const request = new Request(url, {headers});
  const reply = await app.fetch(request, {bindings: {databases: {DB}}});
  assert.equal(reply.status, expected, JSON.stringify(headers));
  assert.equal(await reply.text(), expected === 200 ? "[]" : "Forbidden", JSON.stringify(headers));
}
console.log(`${cases.length} open-header checks passed (Node + Wasm)`);
