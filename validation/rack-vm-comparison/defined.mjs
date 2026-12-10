import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import {pathToFileURL} from "node:url";

const release = path.resolve(process.argv[2], "static/reference");
const {instantiate} = await import(pathToFileURL(path.join(release, "app.mjs")));
const wasm = fs.readFileSync(path.join(release, "app.wasm"));
const app = await instantiate(wasm, {services: {stdio: {
  read() { throw Error("unexpected read"); },
  write() { throw Error("unexpected write"); },
}}});
for (let i = 0; i < 2; i++) {
  const response = await app.call({PATH_INFO:"/check"});
  assert.equal(response.status, 200);
  assert.equal(new TextDecoder().decode(response.body), "instance-variable//class variable/");
  await assert.rejects(() => app.call({PATH_INFO:"/raise"}), /ArgumentError.*comparison failure/);
}
const split = await app.call({PATH_INFO:"/split", QUERY_STRING:"x=1& y=2&"});
assert.equal(split.status, 200);
assert.equal(new TextDecoder().decode(split.body), "x=1/y=2//ASCII-8BIT");
const binary = await app.call({PATH_INFO:"/split", QUERY_STRING:"x=日本語&"});
assert.equal(binary.status, 200);
assert.equal(new TextDecoder().decode(binary.body), "x=日本語//ASCII-8BIT");
console.log(JSON.stringify({definedVariables: true, guestExceptions: true, binaryRegexpSplit: true, requests: 6}));
