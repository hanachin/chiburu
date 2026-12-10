import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { join } from "node:path";

const [directory] = process.argv.slice(2);
assert(directory, "supply the directory containing the test Wasm files");

async function instantiate(filename) {
  const { instance } = await WebAssembly.instantiate(await readFile(join(directory, filename)));
  return instance.exports;
}

const baseline = await instantiate("family-input.wasm");
const shared = await instantiate("family-output.wasm");
for (const application of [baseline, shared]) {
  const memory = new Uint8Array(application.memory.buffer);
  assert.equal(Buffer.from(memory.slice(0, 4)).toString(), "Ruby");
  assert.deepEqual(application.wit_call(), [256, 384, 512, 256, 384, 256]);
  assert.equal(application.published.value, 0);

  const heap = application.alloc_input(0);
  assert.equal(application.alloc_input(64 * 1024 * 1024 - 256), heap);
  assert.throws(() => application.alloc_input(8), WebAssembly.RuntimeError);
}
for (const variant of ["input", "output", "indexed"]) {
  const routes = await instantiate(`family-routes-${variant}.wasm`);
  assert.deepEqual(routes.wit_call(), [2752, 5504, 7680, 50]);
  const literals = await instantiate(`family-literals-${variant}.wasm`);
  assert.deepEqual(literals.wit_call(), [
    -2147483648, -9223372036854775808n, -20, -2147483595, 9223372036854775807n, 33,
    -2147483567, -6000000000n, 61,
  ]);
}
const indexed = await instantiate("family-routes-indexed.wasm");
assert.equal(Buffer.from(indexed.memory.buffer, 0, 4).toString(), "Ruby");
const heap = indexed.alloc_input(0);
assert.equal(indexed.alloc_input(64 * 1024 * 1024 - 256), heap);
assert.throws(() => indexed.alloc_input(8), WebAssembly.RuntimeError);
console.log("Shared bodies preserve direct and mixed call targets, integer literals, row encoding, independent state, and the allocation limit.");
