import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

const module = new WebAssembly.Module(readFileSync(process.argv[2]));
const imports = {};
for (const entry of WebAssembly.Module.imports(module)) {
  assert.equal(entry.kind, 'function');
  (imports[entry.module] ??= {})[entry.name] = () => assert.fail('unexpected Host call');
}
const instance = new WebAssembly.Instance(module, imports);
const { memory, alloc_input: alloc, forwarded_test: get, forwarded_cache_test: cache } = instance.exports;
const view = () => new DataView(memory.buffer);
const snapshot = () => view().getUint32(cache.value, true);
const records = () => view().getUint32(snapshot(), true);
const key = { by: 0, for: 1, host: 2, proto: 3 };
const write = (address, text) => Buffer.from(memory.buffer).write(text, address);
const createHeader = (text, tag = 3) => {
  const length = Buffer.byteLength(text);
  const header = alloc(8 + length);
  view().setUint32(header, tag, true);
  view().setUint32(header + 4, length, true);
  write(header + 8, text);
  return header;
};
const child = (array, index) => view().getUint32(array + 8 + 4 * index, true);
const texts = array => Array.from({ length: view().getUint32(array + 4, true) }, (_, index) => {
  const string = child(array, index);
  return Buffer.from(memory.buffer, string + 8, view().getUint32(string + 4, true)).toString();
});

const header = createHeader('for=a;proto=https;for="b\\c"');
const first = get(header, key.for);
const parsed = records();
assert.ok(parsed);
assert.deepEqual(texts(first), ['a', 'bc']);
assert.deepEqual(texts(get(header, key.proto)), ['https']);
assert.equal(get(header, key.host), 0);
assert.equal(records(), parsed);

// Mutations to a caller's String and Array must not reach the cached spans.
const changed = child(first, 0);
write(changed + 8, 'x');
view().setUint32(first + 8, 0, true);
const again = get(header, key.for);
assert.notEqual(again, first);
assert.notEqual(child(again, 0), changed);
assert.deepEqual(texts(again), ['a', 'bc']);
assert.equal(records(), parsed);

// A new pointer with equal content can reuse the snapshot.
const same = createHeader('for=a;proto=https;for="b\\c"');
assert.deepEqual(texts(get(same, key.for)), ['a', 'bc']);
assert.equal(records(), parsed);

// Edits at the same address, including changes only to the tag, must reparse.
write(header + 8 + 4, 'z');
assert.deepEqual(texts(get(header, key.for)), ['z', 'bc']);
const edited = records();
const binary = 259;
view().setUint32(header, binary, true);
const retagged = get(header, key.for);
assert.deepEqual(texts(retagged), ['z', 'bc']);
assert.notEqual(records(), edited);
assert.equal(view().getUint32(child(retagged, 0), true), binary);
assert.equal(view().getUint32(child(retagged, 1), true), 1027);

// A malformed result is cached, and an edit can make it valid again.
write(header + 8, 'xxx');
assert.equal(get(header, key.for), 0);
assert.equal(get(header, key.proto), 0);
write(header + 8, 'for');
assert.deepEqual(texts(get(header, key.for)), ['z', 'bc']);

const plain = createHeader('for="a";proto=https');
assert.deepEqual(texts(get(plain, key.for)), ['a']);
const plainRecords = records();
const plainEntry = view().getUint32(plainRecords + 4 * key.for, true);
assert.equal(view().getUint32(plainEntry + 4, true), snapshot() + 12 + 5);
assert.deepEqual(texts(get(plain, key.proto)), ['https']);
assert.equal(records(), plainRecords);
write(plain + 8 + 5, 'b');
assert.deepEqual(texts(get(plain, key.for)), ['b']);
assert.notEqual(records(), plainRecords);
console.log(JSON.stringify({ forwarded_cache: true }));
