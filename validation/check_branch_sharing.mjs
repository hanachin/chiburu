import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

function execute(path) {
  const calls = [];
  const { exports } = new WebAssembly.Instance(
    new WebAssembly.Module(readFileSync(path)),
    { host: { tick: value => calls.push(value) } },
  );
  const results = [];
  for (let index = 0; index < 4; index++) {
    for (const choice of [0, 1, 2, 3]) {
      const start = calls.length;
      const value = exports[`variant${index}`](choice);
      results.push({ value, calls: calls.slice(start) });
    }
  }
  return results;
}

assert.equal(process.argv.length, 4);
const [before, after] = process.argv.slice(2).map(execute);
assert.deepEqual(after, before);
for (let index = 0; index < 4; index++) {
  assert.deepEqual(after.slice(index * 4, index * 4 + 4), [
    { value: 108, calls: [100, 200, 300] },
    { value: 58, calls: [100, 400] },
    { value: 78, calls: [100, 200, 500] },
    { value: 108, calls: [100, 200, 300] },
  ]);
}
console.log(JSON.stringify({ passed: true, cases: after.length }));
