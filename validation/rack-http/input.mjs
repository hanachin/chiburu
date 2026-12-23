// Use the real WasmGC entry, including on modules without JS strings or D1.
import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join, resolve} from "node:path";
import {pathToFileURL} from "node:url";

const dir = resolve(process.argv[2]);
const {instantiate} = await import(pathToFileURL(join(dir, "app.mjs")));
const app = await instantiate(await readFile(join(dir, "app.wasm")));
const post = (body, path = "/body", headers) => new Request("https://test.example" + path, {
  method: "POST", body, headers, duplex: "half",
});
const lazy = {deferBody: true};
for (const opts of [lazy, {}]) {
  for (const size of [0, 3, 63, 64, 65, 200000]) {
    const bytes = Uint8Array.from({length: size}, (_, i) => (i * 171) & 255);
    const request = post(bytes);
    const response = await app.fetch(request, {...opts, bodyLimit: size});
    assert.deepEqual(new Uint8Array(await response.arrayBuffer()), bytes);
    assert.equal(request.body.locked, false);
  }
  let cancelled = 0;
  const request = post(new ReadableStream({
    start(controller) {
      controller.enqueue(Uint8Array.of(1, 2));
      controller.enqueue(Uint8Array.of(3, 4));
    },
    cancel() { cancelled++; },
  }), "/body", {"content-length": "1"});
  const response = await app.fetch(request, {...opts, bodyLimit: 3});
  assert.equal(response.status, 413);
  assert.equal(cancelled, 1);
  assert.equal(request.body.locked, false);
  const failed = post(new ReadableStream({start(c) { c.error(Error("read failed")); }}));
  await assert.rejects(app.fetch(failed, opts), /read failed/);
  assert.equal(failed.body.locked, false);
}
for (const bodyLimit of [-1, NaN, 1.5, 1048577]) {
  await assert.rejects(app.fetch(post("a"), {bodyLimit}), RangeError);
}
await assert.rejects(app.fetch(post("a"), {...lazy, measuredLength: true}), /cannot defer/);
await assert.rejects(app.fetch(post("a"), {...lazy, body: "a"}), /cannot defer/);
assert.equal((await app.fetch(post(""), {body: "猫", bodyLimit: 2})).status, 413);

// Only the logical frame size counts, including text held by reference.
for (const options of [lazy, {}]) {
  const full = post(new Uint8Array(1048576 - 100), "/body", {"accept-language": "a".repeat(200)});
  assert.equal((await app.fetch(full, options)).status, 413);
}
const untouched = post("ignored", "/cookies");
assert.equal((await app.fetch(untouched, {...lazy, bodyLimit: 0})).status, 200);
assert.equal(untouched.bodyUsed, false);

// Suspend every state in a stream read before delivering chunks out of order.
const pending = [];
for (let i = 0; i < 12; i++) {
  const read = Promise.withResolvers(), ready = Promise.withResolvers();
  const request = post(new ReadableStream({
    async pull(controller) {
      read.resolve();
      controller.enqueue(await ready.promise);
      controller.close();
    },
  }, {highWaterMark: 0}));
  const reply = app.fetch(request, lazy);
  await Promise.race([read.promise, reply.then(() => assert.fail("missed body read"))]);
  pending.push({ready, reply, value: "沖縄" + i + "x".repeat(i * 127)});
}
for (const {ready, reply, value} of pending.reverse()) {
  ready.resolve(new TextEncoder().encode(value));
  assert.equal(await (await reply).text(), value);
}
// No host operations are required for the same module to run eagerly
// on an engine without JSPI. Load a fresh adapter with that feature off.
const {Suspending} = WebAssembly;
try {
  WebAssembly.Suspending = undefined;
  const plain = await import(pathToFileURL(join(dir, "app.mjs")) + "?plain");
  const eager = await plain.instantiate(await readFile(join(dir, "app.wasm")));
  assert.equal(await (await eager.fetch(post("data"), lazy)).text(), "data");
  assert.equal((await eager.fetch(post("large", "/cookies"), {...lazy, bodyLimit: 1})).status, 413);
} finally {
  WebAssembly.Suspending = Suspending;
}
console.log("Rack input: deferred reads, frame budgets, failure cleanup and reverse completion passed");
