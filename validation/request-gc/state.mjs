// Exercise the guest state before creating any Rack adapter or host binding.
import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join} from "node:path";
import {stringOptions} from "../compile_options.mjs";

const bytes = await readFile(join(process.argv[2], "app.wasm"));
const module = await WebAssembly.compile(bytes, stringOptions);
const frame = Object.create(null);
for (const {module: namespace, name} of WebAssembly.Module.imports(module)) {
  assert.equal(namespace, "chiburu:frame/v1");
  frame[name] = Function.prototype.call.bind(DataView.prototype[name]);
}
const wasm = new WebAssembly.Instance(module, {"chiburu:frame/v1": frame}).exports;
assert.equal(wasm.new_ruby_state.length, 0);
assert.equal(wasm.alloc_input.length, 2);
assert.equal(wasm.wit_call.length, 4);

// Exercise the byte limit at both ends of growth. A tiny application
// starts below one linear-memory page. Filling it exactly must not grow.
{
  const state = wasm.new_ruby_state();
  const start = wasm.alloc_input(0, state);
  const word = new DataView(new ArrayBuffer(4));
  const check = p => wasm.read_frame(word, p, 4, state);
  const limit = 64 * 1024 * 1024;
  assert.throws(() => check(65536), WebAssembly.RuntimeError);
  let boundary = 0;
  while (boundary < 65536) {
    try { check(boundary); }
    catch (error) { assert.ok(error instanceof WebAssembly.RuntimeError); break; }
    boundary += 256;
  }
  assert.ok(start < boundary && boundary < 65536);
  assert.equal(wasm.alloc_input(boundary - start, state), start);
  assert.throws(() => check(boundary), WebAssembly.RuntimeError);
  word.setUint32(0, 0x12345678);
  wasm.write_frame(word, boundary - 4, 4, state);
  assert.equal(wasm.alloc_input(1, state), boundary);
  check(boundary);
  assert.equal(word.getUint32(0), 0);
  check(boundary - 4);
  assert.equal(word.getUint32(0), 0x12345678);
  const end = wasm.alloc_input(0, state);
  assert.throws(() => wasm.alloc_input(limit - end + 1, state), WebAssembly.RuntimeError);
  assert.equal(wasm.alloc_input(limit - end, state), end);
  check(limit - 4);
  assert.throws(() => check(limit - 3), WebAssembly.RuntimeError);
  assert.equal(wasm.alloc_input(0, state), limit);
  assert.throws(() => wasm.alloc_input(1, state), WebAssembly.RuntimeError);
}

// An empty Rack field list and an empty body each occupy one length word.
const input = new DataView(new ArrayBuffer(8));
const pending = Array.from({length: 32}, () => {
  const state = wasm.new_ruby_state();
  const p = wasm.alloc_input(input.byteLength, state);
  wasm.write_frame(input, p, input.byteLength, state);
  return {state, p};
});
assert.equal(new Set(pending.map(x => x.p)).size, 1);
assert.equal(new Set(pending.map(x => x.state)).size, pending.length);

for (const {p, state} of pending.reverse()) {
  const [status, result, size] = wasm.wit_call(p, input.byteLength, state, null);
  assert.equal(status, 0);
  const output = new DataView(new ArrayBuffer(size));
  wasm.read_frame(output, result, size, state);
  assert.equal(output.getUint32(0, true), 200);
  assert.ok(new TextDecoder().decode(output).includes("Hello, Chiburu!"));
  // The entry guard belongs to the state, even if the caller changes host.
  assert.deepEqual(wasm.wit_call(p, input.byteLength, state, {}), [1, 0, 0]);
}
console.log("32 independent Ruby states, no host services, one Rack entry per state");
