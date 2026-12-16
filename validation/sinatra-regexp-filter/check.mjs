import {stringOptions} from "../compile_options.mjs";
import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join, resolve} from "node:path";
import {pathToFileURL} from "node:url";

const release = resolve(process.argv[2]);
const {instantiate} = await import(pathToFileURL(join(release, "app.mjs")));
const wasm = await WebAssembly.compile(await readFile(join(release, "app.wasm")), stringOptions);
const cases = JSON.parse(await readFile(process.argv[3], "utf8"));

for (const [path, authorized, status, contentType, body] of cases) {
  const app = await instantiate(wasm);
  const fields = authorized ? {CHIBURU_ACCESS_EMAIL: "user@example.com"} : {};
  const response = await app.fetch(new Request("https://example.org" + path), {fields});
  assert.deepEqual([response.status, response.headers.get("content-type"), await response.text()],
    [status, contentType, body], `${path}, authorized=${authorized}`);
}
console.log(`${cases.length} Sinatra responses matched CRuby`);
