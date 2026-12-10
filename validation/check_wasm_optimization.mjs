import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';

// Generate the fixtures with the corresponding Rust tests.
const [directory] = process.argv.slice(2);
if (!directory) throw new Error('usage: node check_wasm_optimization.mjs FIXTURE_DIRECTORY');
const bytes = name => fs.readFileSync(path.join(directory, name + '.wasm'));
const instantiate = name => new WebAssembly.Instance(new WebAssembly.Module(bytes(name))).exports;

const unshared = instantiate('scalar-unshared');
const shared = instantiate('scalar-shared');
const inputs = [];
for (const length of [0, 1, 7, 64, 180]) {
  const outputs = [unshared, shared].map(exports => {
    const pointer = 256;
    const memory = Buffer.from(exports.memory.buffer);
    memory.writeUInt32LE(3, pointer);
    memory.writeUInt32LE(length, pointer + 4);
    memory.fill(65, pointer + 8, pointer + 8 + length);
    return [exports.generic(pointer), exports.projected(pointer)];
  });
  assert.deepEqual(outputs[0], [length, length]);
  assert.deepEqual(outputs[0], outputs[1]);
  inputs.push({length, generic: outputs[1][0], projected: outputs[1][1]});
}
assert.deepEqual(Buffer.from(unshared.memory.buffer), Buffer.from(shared.memory.buffer));
for (const exports of [unshared, shared]) {
  for (const fn of [exports.generic, exports.projected]) {
    assert.throws(() => fn(65535), WebAssembly.RuntimeError);
  }
}

const packingBefore = instantiate('packing-input');
const packingAfter = instantiate('packing-output');
assert.equal(packingBefore.read(), 65);
assert.equal(packingAfter.read(), 65);
assert.deepEqual(Buffer.from(packingBefore.memory.buffer), Buffer.from(packingAfter.memory.buffer));

const chunkedBefore = instantiate('chunked-packing-input');
const chunkedAfter = instantiate('chunked-packing-output');
assert.equal(chunkedBefore.read(), 65);
assert.equal(chunkedAfter.read(), 65);
assert.equal(chunkedAfter.memory.buffer.byteLength, 4 * 65536);
assert.deepEqual(Buffer.from(chunkedBefore.memory.buffer), Buffer.from(chunkedAfter.memory.buffer));

for (const name of ['multi-exit-input', 'multi-exit-output']) {
  for (const [x, values] of [[0, [1, 2, 10]], [1, [5, 6, 11]], [2, [3, 4, 12]]]) {
    const instance = instantiate(name);
    assert.deepEqual(instance.wit_call(x), values);
    assert.deepEqual(instance.wit_call(x), [1, 0, 0]);
  }
}

const argumentsResult = ['arguments-input', 'arguments-output'].map(name => {
  let calls = 0;
  const module = new WebAssembly.Module(bytes(name));
  const {wit_call} = new WebAssembly.Instance(module, {host: {effect: () => ++calls}}).exports;
  assert.equal(wit_call.length, 1);
  assert.deepEqual(wit_call(9), [3, -3999988n]);
  assert.deepEqual(wit_call(-1), [3, -3999988n]);
  assert.equal(calls, 2);
  return {bytes: bytes(name).length, calls};
});

for (const variant of ['input', 'output']) {
  const branches = instantiate('outlined-branches-' + variant);
  for (let i = 0; i < 4; i++) {
    const run = branches['variant' + i];
    const literal = 1000 + 60 * i;
    assert.equal(run(3, 1, 0), 3 * 17 + 7 + literal);
    assert.equal(run(3, 1, 1), 3 * 17 - 5 + literal);
    assert.equal(run(3, 0, 6), 3 - literal);
    assert.throws(() => run(3, 1, 6), WebAssembly.RuntimeError);
  }
  assert.deepEqual(instantiate('table-results-' + variant).wit_call(), [33, 11, 11, 23]);
}

for (const variant of ['input', 'output']) {
  assert.equal(instantiate('simplify-' + variant).wit_call(), 9);
  const trap = instantiate('simplify-trap-' + variant);
  assert.throws(() => trap.wit_call(), WebAssembly.RuntimeError);
  assert.equal(trap.effect.value, 1);
}

console.log(JSON.stringify({
  sharing: {before_bytes: bytes('scalar-unshared').length, after_bytes: bytes('scalar-shared').length,
    inputs, traps_preserved: 2, full_memory_matches: true},
  initial_data: {before_bytes: bytes('packing-input').length, after_bytes: bytes('packing-output').length,
    overlap_value: packingAfter.read(), full_memory_matches: true},
  chunked_data: {before_bytes: bytes('chunked-packing-input').length,
    after_bytes: bytes('chunked-packing-output').length, full_memory_matches: true, memory_pages: 4},
  arguments: {before_bytes: argumentsResult[0].bytes, after_bytes: argumentsResult[1].bytes,
    preserved_host_calls: argumentsResult[1].calls, outputs_match: true},
  outlining: {before_bytes: bytes('outlined-branches-input').length,
    after_bytes: bytes('outlined-branches-output').length, preserved_traps: 4,
    indirect_results_match: true},
  simplification: {before_bytes: bytes('simplify-input').length,
    after_bytes: bytes('simplify-output').length, branch_results_match: true,
    division_trap_and_prior_write_preserved: true},
  node: process.version,
}, null, 2));
