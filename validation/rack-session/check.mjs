import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join, resolve} from "node:path";
import {pathToFileURL} from "node:url";
import {execFileSync} from "node:child_process";

const release = resolve(process.argv[2]);
const {instantiate} = await import(pathToFileURL(join(release, "app.mjs")));
const wasm = await readFile(join(release, "app.wasm"));
const app = await instantiate(wasm, {
  services: {stdio: {write: bytes => ({ok: bytes.length})}},
});
const secret = "fixture-only-".repeat(6);
assert.ok(!wasm.includes(secret));
assert.ok(!(await readFile(join(release, "app.mjs"), "utf8")).includes(secret));
const samples = [];
const plain = !process.argv[3];
const pathFor = name => "/hello/" + name;
const expected = (name, n) => plain ? "Count " + n : "Hello " + name + "! " + n;
const [rows, rackCookie] = plain ? [[
  ["Ada", "/hello/Ada", 200, "Count 1"],
  ["Ada", "/hello/Ada", 200, "Count 2"],
  ["Ada", "/reset", 200, "reset"],
  ["Ada", "/hello/Ada", 200, "Count 1"],
]] : JSON.parse(await readFile(process.argv[3], "utf8"));

async function request(path, cookie, sessionSecret = secret) {
  const url = new URL(path, "https://example.org");
  const response = await app.fetch(new Request(url, {headers: cookie ? {cookie} : {}}), {bindings: {sessionSecret}});
  const body = await response.text();
  const set = response.headers.get("set-cookie");
  assert.ok(set, path + " missing Set-Cookie, status " + response.status);
  const [pair, ...attributes] = set.split(";");
  assert.ok(pair.startsWith("rack.session="));
  const wire = decodeURIComponent(pair.slice("rack.session=".length));
  const result = {pair, wire, attributes, status: response.status, body};
  samples.push([sessionSecret, result]);
  return result;
}

for (const bindings of [{}, {sessionSecret: "too short"}]) {
  await assert.rejects(app.fetch(new Request("https://example.org/hello/Ada"), {bindings}),
    /uncaught Guest exception|sessionSecret/);
}

const jar = new Map();
const history = [];
for (const [name, path, status, body, attributes] of rows) {
  const previous = jar.get(name);
  const current = await request(path, previous?.pair);
  assert.deepEqual([current.status, current.body], [status, body]);
  if (attributes) assert.deepEqual(current.attributes, attributes);
  history.push([previous, current, path]);
  jar.set(name, current);
}
if (rackCookie) {
  const fromRack = await request(pathFor("Ada"), rackCookie);
  assert.equal(fromRack.body, expected("Ada", 2));
}
const ada = jar.get("Ada");
const damaged = Buffer.from(ada.wire, "base64");
damaged[45] ^= 1;
const rejected = [];
for (const input of ["", "garbage", "%ff", "%C0%AF", "%2G", encodeURIComponent(damaged.toString("base64"))]) {
  const invalid = await request(pathFor("Ada"), "rack.session=" + input);
  assert.equal(invalid.body, expected("Ada", 1));
  rejected.push(invalid);
}
const [a, b, c] = await Promise.all([
  request(pathFor("Ada"), ada.pair),
  request(pathFor("New")),
  request(pathFor("Other"), ada.pair, "another-fixture".repeat(5)),
]);
assert.deepEqual([a.body, b.body, c.body], [expected("Ada", 2), expected("New", 1), expected("Other", 1)]);
const decoded = JSON.parse(execFileSync("bundle", ["exec", "ruby", join(import.meta.dirname, "decode.rb")], {
  env: {...process.env, BUNDLE_GEMFILE: resolve(import.meta.dirname, "../../examples/sinatra-blog/Gemfile"), RUBY_BOX: "0"},
  input: JSON.stringify(samples.map(([key, result]) => [key, result.wire])),
}));
samples.forEach(([, result], index) => { result.data = decoded[index]; });
for (const [previous, current, path] of history) {
  assert.ok(current.data.session_id);
  if (path === "/reset") {
    assert.notEqual(current.data.session_id, previous.data.session_id);
    assert.equal(current.data.count, undefined);
  } else {
    if (previous) assert.equal(current.data.session_id, previous.data.session_id);
  }
}
for (const invalid of rejected) assert.notEqual(invalid.data.session_id, ada.data.session_id);
assert.equal(new Set([a.data.session_id, b.data.session_id, c.data.session_id]).size, 3);
console.log("Session restore, destroy, concurrent RubyStates and invalid cookies passed");

if (!plain && process.env.CHIBURU_TEST_WORKERD === "1") {
  const {worker} = await import("./worker.mjs");
  const mf = await worker(release, secret);
  try {
    const call = cookie => mf.dispatchFetch("https://example.org/hello/Ada", {headers: {cookie}});
    const response = await call(rackCookie);
    assert.equal(await response.text(), expected("Ada", 2));
    const next = response.headers.get("set-cookie").split(";")[0];
    assert.equal(await (await call(next)).text(), expected("Ada", 3));
    const invalid = "rack.session=" + encodeURIComponent(damaged.toString("base64"));
    assert.equal(await (await call(invalid)).text(), expected("Ada", 1));
    console.log("workerd restored CRuby and Worker cookies and rejected an invalid tag");
  } finally {
    await mf.dispose();
  }
}
