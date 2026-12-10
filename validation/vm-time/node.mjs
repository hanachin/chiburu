import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import path from "node:path";
import {pathToFileURL} from "node:url";

const [directory, casesPath] = process.argv.slice(2);
const asset = file => path.resolve(directory, file);
const json = async file => JSON.parse(await readFile(file));
const wasm = async file => WebAssembly.compile(await readFile(asset(file)));
const [manifest, cases] = await Promise.all([json(asset("release.json")), json(casesPath)]);
assert.equal(manifest.execution_backend, "aot-with-vm");
assert.equal(manifest.request_replay, false);
const [op] = manifest.returning_operations;
assert.equal(op?.operation, "vm-time.strftime");
const [primary, provider, {instantiate}, time] = await Promise.all([
  wasm("app.wasm"), wasm(op.path), import(pathToFileURL(asset("app.mjs"))),
  import(pathToFileURL(asset("time-vm/app.mjs"))),
]);
assert(!WebAssembly.Module.exports(provider).some(item => item.name === "wit_call"));
const format = await time.instantiate(provider);
assert.throws(() => format(-(1n << 60n), -1, 32), /Time VM operation failed/);
assert.throws(() => format((1n << 60n) - 1n, 1, 32), /Time VM operation failed/);
const decoder = new TextDecoder();
const rows = [];
for (const test of cases) {
  const events = [];
  const seconds = BigInt(test.seconds);
  const app = await instantiate(primary, {
    loadTimeVM() { events.push("vm"); return provider; },
    services: {
      timestamp: {
        now() { events.push("clock"); return {ok: {seconds, nanoseconds: 123456789}}; },
        "local-offset"(value) {
          assert.equal(value, seconds);
          events.push("offset");
          return {ok: test.offset};
        },
      },
      stdio: {write(bytes) { events.push(decoder.decode(bytes)); return {ok: bytes.length}; }},
    },
  });
  assert.deepEqual(events, []);
  const result = await app.call({PATH_INFO: test.path});
  assert.equal(result.status, 200);
  assert.equal(decoder.decode(result.body), test.body);
  const expected = test.path === "/local" ? ["before", "clock", "offset", "vm", "after"] :
    test.path === "/iso" ? ["clock", "offset", "vm"] : [];
  assert.deepEqual(events, expected);
  if (expected.length) assert.deepEqual(format(seconds, test.offset, test.path === "/iso" ? 84 : 32), {ok: test.body});
  rows.push({path: test.path, body: test.body, events});
}
console.log(JSON.stringify(rows));
