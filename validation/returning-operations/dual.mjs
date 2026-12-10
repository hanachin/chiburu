import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import path from "node:path";
import {pathToFileURL} from "node:url";

const root = path.resolve(process.argv[2]);
const bytes = file => readFile(path.join(root, file));
const release = JSON.parse(await bytes("release.json"));
const {instantiate} = await import(pathToFileURL(path.join(root, "app.mjs")));
const primary = await WebAssembly.compile(await bytes("app.wasm"));
const modules = new Map();
for (const operation of release.returning_operations) {
  const provider = await WebAssembly.compile(await bytes(operation.path));
  assert(!WebAssembly.Module.exports(provider).some(item => item.name === "wit_call"));
  modules.set(operation.operation, provider);
}
const uri = "uri.decode-component";
const string = "returning-string.swapcase";
assert.deepEqual([...modules.keys()], [uri, string]);
const loads = [];
const app = await instantiate(primary, {
  services: {stdio: {
    read() { return {ok: new Uint8Array()}; },
    write() { throw new Error("unexpected stdio.write"); },
  }},
  loadFullVM() { loads.push(uri); return modules.get(uri); },
  loadStringVM() { loads.push(string); return modules.get(string); },
});
assert.equal((await app.call({})).status, 400);
assert.deepEqual(loads, []);
const response = await app.call({PATH_INFO: "/Ab%20D"});
assert.equal(response.status, 200);
const body = new TextDecoder().decode(response.body);
assert.equal(body, "/Ab D//aB%20d");
assert.deepEqual(loads, [uri, string]);
console.log(JSON.stringify({body, loads}));
