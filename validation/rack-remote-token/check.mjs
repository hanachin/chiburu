import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join, resolve} from "node:path";
import {pathToFileURL} from "node:url";

const release = resolve(process.argv[2]);
const {instantiate} = await import(pathToFileURL(join(release, "app.mjs")));
const wasm = await readFile(join(release, "app.wasm"));
const app = await instantiate(wasm, {
  services: {stdio: {write: bytes => ({ok: bytes.length})}},
});
const secret = "fixture-only-".repeat(6);
assert.ok(!wasm.includes(secret));
assert.ok(!(await readFile(join(release, "app.mjs"), "utf8")).includes(secret));
const [rackCookie, checks, flow, paths] = JSON.parse(await readFile(process.argv[3], "utf8"));
async function compare(fetch) {
  for (const [token, status, expectedBody] of checks) {
    const response = await fetch("https://example.org/count", {
      method: "POST",
      headers: {cookie: rackCookie, "sec-fetch-site": "cross-site", "x-csrf-token": token},
    });
    assert.deepEqual([response.status, await response.text()], [status, expectedBody]);
  }
  for (const [path, status, body] of paths) {
    const response = await fetch("https://example.org" + path, {});
    assert.deepEqual([response.status, await response.text()], [status, body], path);
  }
  let cookie = rackCookie;
  for (const [path, status, body] of flow) {
    const response = await fetch("https://example.org" + path, path === "/count" ? {
      method: "POST",
      headers: {cookie, "sec-fetch-site": "cross-site", "x-csrf-token": checks[0][0]},
    } : {headers: {cookie}});
    assert.deepEqual([response.status, await response.text()], [status, body], path);
    cookie = response.headers.get("set-cookie").split(";")[0];
  }
}

await compare((url, init) => app.fetch(new Request(url, init), {bindings: {sessionSecret: secret}}));
console.log("Session changes across routes and cross-site POSTs matched Rack::Protection");
if (process.env.CHIBURU_TEST_WORKERD === "1") {
  const {worker} = await import("../rack-session/worker.mjs");
  const mf = await worker(release, secret);
  try {
    await compare((url, init) => mf.dispatchFetch(url, init));
    console.log("workerd matched Rack::Protection across routes and for all CSRF tokens");
  } finally {
    await mf.dispose();
  }
}
