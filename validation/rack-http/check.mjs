import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join, resolve} from "node:path";
import {pathToFileURL} from "node:url";

const release = resolve(process.argv[2]);
const {instantiate} = await import(pathToFileURL(join(release, "app.mjs")));
const app = await instantiate(await readFile(join(release, "app.wasm")));
const send = (path, headers = {}, options = {}) => app.fetch(new Request("https://test.example" + path, {headers, ...options}));
const cookies = ["a=1; Expires=Wed, 21 Oct 2037 07:28:00 GMT", "b=2"];
const response = await send("/cookies");
assert.deepEqual(response.headers.getSetCookie(), cookies);
assert.equal(response.headers.has("x-empty"), false);
assert.equal(response.headers.get("x-single"), "ok");
const enc = new TextEncoder(), dec = new TextDecoder();
const raw = await app.handle({fields: [{name: "PATH_INFO", value: enc.encode("/cookies")}], body: new Uint8Array()});
assert.deepEqual(raw.headers.map(({name,value}) => [name, dec.decode(value)]),
  [...cookies.map(c => ["set-cookie", c]), ["x-single", "ok"]]);
assert.equal((await app.call({PATH_INFO: "/cookies"})).headers["set-cookie"], cookies.join("\n"));
{
  const path = "/values";
  assert.deepEqual((await send(path, {"x-values": "a=1|b=2"})).headers.getSetCookie(), ["a=1", "b=2"]);
  assert.deepEqual((await send(path)).headers.getSetCookie(), []);
  assert.equal((await send(path, {"x-values": Array(4096).fill("v").join("|")})).headers.getSetCookie().length, 4096);
  await assert.rejects(() => send(path, {"x-values": Array(4097).fill("v").join("|")}));
}
assert.equal(await (await send("/", {"accept-language": "ja", "x-irrelevant": "ignored"})).text(), "ja");
assert.equal(await (await send("/", {"accept_language": "collision"})).text(), "missing");
assert.equal((await send("/conditional")).status, 200);
const fresh = await send("/conditional", {"if-none-match": '"v1"'});
assert.equal(fresh.status, 304);
assert.equal(fresh.body, null);
assert.equal((await send("/", {}, {method: "HEAD"})).body, null);
assert.equal(await (await send("/body", {}, {method: "POST", body: "data"})).text(), "data");
await assert.rejects(() => send("/scalar"), TypeError);
await assert.rejects(() => send("/element"), TypeError);
console.log("Rack HTTP request fields, body, repeated headers and field limits passed");
