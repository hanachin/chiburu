import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join, resolve} from "node:path";
import {pathToFileURL} from "node:url";

const release = resolve(process.argv[2]);
const {instantiate} = await import(pathToFileURL(join(release, "app.mjs")));
const app = await instantiate(await readFile(join(release, "app.wasm")), {
  services: {stdio: {write: bytes => ({ok: bytes.length})}},
});
const cases = JSON.parse(await readFile(process.argv[3], "utf8"));
for (const [method, url, type, body, override, status, expected] of cases) {
  const headers = {"content-type": type, "content-length": String(Buffer.byteLength(body))};
  if (override) headers["x-http-method-override"] = override;
  const response = await app.fetch(new Request(url, {method, headers, body}));
  assert.deepEqual([response.status, await response.text()], [status, expected], `${method} ${url} ${body}`);
}
console.log(`${cases.length} polymorphic dispatch cases matched CRuby`);
