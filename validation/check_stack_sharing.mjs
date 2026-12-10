import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

function execute(path) {
  const calls = [];
  const imports = { host: { tick: value => calls.push(value) } };
  const module = new WebAssembly.Module(readFileSync(path));
  const { exports } = new WebAssembly.Instance(module, imports);
  const forwarded = [-2147483648, -17, 0, 17, 2147483647].map(exports.forward);
  const slices = [0, 1, 2, 3].map(index =>
    [[0n, 0], [1234n, -1], [-1n, 4], [2n ** 63n - 1n, 1]].map(([a, b]) =>
      exports[`slice${index}`](a, b)));
  return { calls, forwarded, slices };
}

assert.equal(process.argv.length, 4);
const [before, after] = process.argv.slice(2).map(execute);
assert.deepEqual(before, after);
assert.deepEqual(after.calls, [10, 20, 10, 20, 10, 20, 10, 20, 10, 20]);
console.log(JSON.stringify({ passed: true, cases: 21, host_calls: after.calls.length }));
