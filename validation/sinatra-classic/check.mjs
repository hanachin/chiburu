import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join, resolve} from "node:path";
import {pathToFileURL} from "node:url";
import {stringOptions} from "../compile_options.mjs";

const release = resolve(process.argv[2]);
const [mode, cases] = JSON.parse(await readFile(process.argv[3], "utf8"));
const {instantiate} = await import(pathToFileURL(join(release, "app.mjs")));
const wasm = await WebAssembly.compile(await readFile(join(release, "app.wasm")), stringOptions);
const decoder = new TextDecoder();
const lines = [];
let reads = 0, elapsed = 0;
const app = await instantiate(wasm, {
  processClock: {monotonic() { return 123000 + reads++ * elapsed; }},
  services: {stdio: {write(data) { lines.push(decoder.decode(data)); return {ok: data.length}; }}},
});
assert.equal(mode, "production");
assert.deepEqual(new Set(cases.map(row => row[5])), new Set([200, 400, 404]));
for (const [method, host, path, query, elapsedMs, status, headers, body, log] of cases) {
  const label = JSON.stringify([method, host, path, query]);
  lines.length = 0;
  elapsed = elapsedMs;
  reads = 0;
  const reply = await app.call({
    REQUEST_METHOD:method, SCRIPT_NAME:"", PATH_INFO:path, QUERY_STRING:query,
    HTTP_HOST:host, SERVER_NAME:"localhost", SERVER_PORT:"80",
    CHIBURU_URL_SCHEME:"http",
  });
  assert.equal(reply.status, status, label);
  assert.equal(decoder.decode(reply.body), body, label);
  for (const [key, value] of Object.entries(headers)) assert.equal(reply.headers[key], value, label);
  assert.equal(reads, 2, label);
  const access = lines.filter(line => line.includes(`"${method} `));
  assert.deepEqual(access.map(line => line.replace(/\[.+?\]/, "[time]")), [log], label);
}
console.log(mode, cases.length, "Classic responses and access logs matched CRuby");
