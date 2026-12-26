import {stringOptions} from "../compile_options.mjs";
import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join, resolve} from "node:path";
import {pathToFileURL} from "node:url";

const release = resolve(process.argv[2]);
const {instantiate} = await import(pathToFileURL(join(release, "app.mjs")));
const wasm = await WebAssembly.compile(await readFile(join(release, "app.wasm")), stringOptions);
const cases = JSON.parse(await readFile(process.argv[3], "utf8"));

assert.ok(cases.some(([, , , headers]) => headers["x-frame-options"] === "SAMEORIGIN"));
for (const [url, authorized, status, headers, body] of cases) {
  const app = await instantiate(wasm);
  const fields = authorized ? {CHIBURU_ACCESS_EMAIL: "user@example.com"} : {};
  const response = await app.fetch(new Request(url), {fields});
  const actual = Object.fromEntries(Object.keys(headers).map(name => [name, response.headers.get(name)]));
  assert.deepEqual([response.status, actual, await response.text()],
    [status, headers, body], `${url}, authorized=${authorized}`);
}
console.log(`${cases.length} Sinatra responses matched CRuby`);
