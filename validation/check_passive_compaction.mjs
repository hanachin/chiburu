import assert from "node:assert/strict";
import fs from "node:fs";

function instantiate(path) {
  return new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(path))).exports;
}

const [input, output] = process.argv.slice(2).map(instantiate);
const memory = instance => Buffer.from(instance.memory.buffer);
assert.deepEqual(memory(input), memory(output));
assert.equal(memory(output).subarray(8, 11).toString(), "uvc");
assert.equal(memory(output).subarray(32, 34).toString("hex"), "0000");

for (const instance of [input, output]) {
  instance.copy();
  assert.equal(memory(instance).subarray(32, 34).toString(), "XY");
  assert.throws(() => instance.copy(), WebAssembly.RuntimeError);
}
assert.deepEqual(memory(input), memory(output));
console.log(JSON.stringify({ passed: true, full_memory_equal: true, start_preserved: true, data_drop_trap: true }));
