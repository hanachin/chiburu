import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {stringOptions} from "../compile_options.mjs";
import {readFileSync} from "node:fs";
import {join, resolve} from "node:path";
import {pathToFileURL} from "node:url";

const release = resolve(process.argv[2]);
const {instantiate} = await import(pathToFileURL(join(release, "app.mjs")));
const wasm = await readFile(join(release, "app.wasm"));
const imports = WebAssembly.Module.imports(await WebAssembly.compile(wasm, stringOptions));
for (const name of ["aes-gcm-encrypt", "aes-gcm-decrypt", "hmac-sha256"]) {
  assert.ok(imports.some(i => i.name === name), name);
}
assert.ok(!imports.some(i => i.module.includes("session-cookie")));
const app = await instantiate(wasm);
const [cookie, other] = JSON.parse(readFileSync(0, "utf8"));

async function call(path, query, status = 200) {
  const res = await app.fetch(new Request("https://example.org/" + path + "?" + query));
  const body = await res.text();
  assert.equal(res.status, status, path + " " + body);
  return body;
}

assert.equal(await call("decrypt", cookie), "沖縄");
assert.equal(await call("decrypt", other, 400), "invalid");
for (const offset of [0, 1, 33, 45, 61]) {
  const bytes = Buffer.from(cookie, "base64");
  bytes[offset] ^= 1;
  assert.equal(await call("decrypt", bytes.toString("base64"), 400), "invalid");
}
for (const invalid of ["", "not-base64!", "Ag==", cookie + "="]) {
  assert.equal(await call("decrypt", invalid, 400), "invalid");
}
const inputs = ["", "hello", "hello", "a".repeat(32), "z".repeat(516)];
const results = await Promise.all(inputs.map(async text => {
  const wire = await call("encrypt", text);
  assert.equal(await call("decrypt", wire), text);
  return [wire, text];
}));
assert.notEqual(results[1][0], results[2][0]);
process.stdout.write(JSON.stringify(results));
