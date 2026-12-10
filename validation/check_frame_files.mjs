import assert from "node:assert/strict";
import fs from "node:fs";

const [dir] = process.argv.slice(2);
const {exports: {memory, address, read}} = new WebAssembly.Instance(
  new WebAssembly.Module(fs.readFileSync(dir + "/frame-files.wasm")),
);
const [expected, inline] = JSON.parse(fs.readFileSync(dir + "/frame-files-original.json", "utf8"));
const bytes = new Uint8Array(memory.buffer);
const view = new DataView(memory.buffer);
const [first, second, kept] = [0, 1, 2].map(address);
function data(object, pointer) {
  assert.equal(view.getUint32(object, true), 3);
  return Buffer.from(bytes.slice(pointer, pointer + view.getUint32(object + 4, true)));
}
const buffer = object => view.getUint32(object + 8, true);
assert.equal(kept, inline);
for (const object of [first, second]) {
  assert.equal(object & 7, 4);
  assert.equal(buffer(object), 0xffffffff);
}
assert.equal(kept & 7, 0);
assert.equal(read(kept), kept + 8);
assert.equal(data(kept, kept + 8).toString(), expected[2]);
const firstPointer = read(first);
assert.equal(data(first, firstPointer).toString(), expected[0]);
assert.equal(buffer(first), firstPointer);
assert.equal(buffer(second), 0xffffffff);
assert.equal(read(first), firstPointer);
const secondPointer = read(second);
assert.notEqual(firstPointer, secondPointer);
assert.equal(buffer(second), secondPointer);
assert.equal(data(second, secondPointer).toString(), expected[1]);
console.log(JSON.stringify({passed: true, deferred_frames: 2, inline_frames: 1}));
