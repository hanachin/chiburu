import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join, resolve} from "node:path";
import {pathToFileURL} from "node:url";

const release = resolve(process.argv[2]);
const {instantiate} = await import(pathToFileURL(join(release, "app.mjs")));
const app = await instantiate(await readFile(join(release, "app.wasm")));
const [cases, expected] = JSON.parse(await readFile(process.argv[3], "utf8"));
const url = "https://example.org/";
const get = cookie => app.fetch(new Request(url, {headers: cookie ? {cookie} : {}}));
for (const [cookie, status, body] of cases) {
  const response = await get(cookie);
  assert.deepEqual([response.status, await response.text()], [status, body], String(cookie));
}
const response = await app.fetch(new Request(url + "theme", {method: "POST"}));
const cookie = response.headers.get("set-cookie");
assert.deepEqual([response.status, response.headers.get("location"), cookie], expected);
assert.equal(await (await get(cookie.split(";")[0])).text(), "dark");
assert.equal(await (await get()).text(), "light");
console.log("Cookie parsing and Set-Cookie matched CRuby");
