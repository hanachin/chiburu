import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join, resolve} from "node:path";
import {pathToFileURL} from "node:url";
import {observeInstances} from "../observe_instances.mjs";

const release = resolve(process.argv[2]);
const {instantiate} = await import(pathToFileURL(join(release, "app.mjs")));
const reads = [];
const restore = observeInstances({imports(bindings) {
  const bridge = bindings["chiburu:bridge/v1"];
  if (!bridge?.["request-header"]) return;
  const lookup = bridge["request-header"];
  bridge["request-header"] = (key, probe, state) => {
    reads.push([key, probe]);
    return lookup(key, probe, state);
  };
}});
const app = await instantiate(await readFile(join(release, "app.wasm")));
restore();
const headers = {"x-foo": "old", "authorization": "unused"};
const get = async (path, key = "X_FOO", input = headers, fields = {}) => {
  const request = new Request("https://one.example/" + path + "?" + key, {headers: input});
  const response = await app.fetch(request, {fields});
  return response.text();
};
const lazy = process.argv.includes("--lazy");
assert.equal(await get("skip"), "ok");
assert.deepEqual(reads, []);
assert.equal(await get("present"), "yes");
if (lazy) assert.deepEqual(reads.splice(0), [["HTTP_X_FOO", 1]]);
assert.equal(await get("alias"), "changed");
if (lazy) assert.deepEqual(reads.splice(0), [["HTTP_X_FOO", 0]]);
assert.equal(await get("literal"), "old");
assert.equal(await get("any", "HTTP_X_FOO"), "old");
assert.equal(await get("any", "rack.input"), "other");
assert.equal(await get("any", "rack.url_scheme"), "https");
assert.equal(await get("any", "rack.run_once"), "other");
assert.equal(await get("value"), "old");
assert.equal(await get("value", "X_FOO", {"x-foo": ""}), "");
assert.equal(await get("value", "X_FOO", {}), "absent");
assert.equal(await get("value", "X_FOO", {"x-foo": "café"}), "café");
assert.equal(await get("value", "X_foo"), "absent");
const allowed = !process.argv.includes("--closed");
assert.equal(await get("value", "X_BAR", {"x-bar": "visible"}), allowed ? "visible" : "absent");
assert.equal(await get("present", "X_BAR", {"x-bar": "visible"}), allowed ? "yes" : "no");
assert.equal(await get("any", "HTTP_X-FOO"), "other");
assert.equal(await get("present", "ABSENT"), "no");
assert.equal(await get("value", "HOST", {host: "two.example"}), "one.example");
assert.equal(await get("value", "PROXY", {proxy: "hidden"}), "absent");
assert.equal(await get("value", "CONTENT_TYPE", {"content-type": "text/plain"}), "absent");
assert.equal(await get("value", "X_FOO", {"x_foo": "ambiguous"}), "absent");
assert.equal(await get("value", "X_FOO", headers, {HTTP_X_FOO: "override"}), "override");
assert.equal(await get("value", "X_FOO", headers, {HTTP_X_FOO: null}), "absent");
assert.equal(await get("store"), "new/new-deleted");
assert.equal(await get("store", "X_BAR"), "old/new-old");
assert.equal(await get("nil"), "assigned");
assert.equal(await get("clear"), "gone");
// A suspended body read must still see the headers as they were at dispatch.
const pending = new Request("https://one.example/value?X_FOO", {method: "POST", headers, body: "data"});
const original = app.fetch(pending);
pending.headers.set("x-foo", "after dispatch");
assert.equal(await (await original).text(), "old");
if (lazy) {
  const large = {"x-foo": "a".repeat(1024 * 1024)};
  assert.equal(await get("skip", "X_FOO", large), "ok");
  assert.equal(await get("present", "X_FOO", large), "yes");
  const over = await app.fetch(new Request("https://one.example/value?X_FOO", {headers: large}));
  assert.equal(over.status, 413);
}
const fields = {PATH_INFO: "/alias", QUERY_STRING: "X_FOO", HTTP_X_FOO: "wire"};
assert.equal(new TextDecoder().decode((await app.call(fields)).body), "changed");
const values = Array.from({length: 12}, (_, i) => String(i));
assert.deepEqual(await Promise.all(values.map(v => get("value", "X_FOO", {"x-foo": v}))), values);
assert(!reads.some(([key]) => key === "HTTP_AUTHORIZATION"));
console.log("Computed Rack keys, identity, mutation, isolation and header transfer passed");
