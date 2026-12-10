import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

function execute(path) {
  const observations = [];
  let exports;
  ({ exports } = new WebAssembly.Instance(new WebAssembly.Module(readFileSync(path)), {
    host: { tick(index) {
      const global = exports[`g${index}`];
      observations.push([index, global.value]);
      global.value += 100n;
    } },
  }));
  const cases = [];
  for (let index = 0; index < 16; index++) {
    for (const choice of [0, 1, 2]) {
      exports[`g${index}`].value = 0n;
      const start = observations.length;
      let result;
      try { result = exports[`variant${index}`](choice); }
      catch (error) {
        assert.ok(error instanceof WebAssembly.RuntimeError);
        result = "trap";
      }
      cases.push({ result, callbacks: observations.slice(start), final: exports[`g${index}`].value });
    }
  }
  return cases;
}

assert.equal(process.argv.length, 4);
const [before, after] = process.argv.slice(2).map(execute);
assert.deepEqual(after, before);
for (let index = 0; index < 16; index++) {
  const expected = BigInt(117 + index);
  for (let choice = 0; choice < 3; choice++) {
    assert.deepEqual(after[index * 3 + choice], {
      result: choice === 2 ? "trap" : expected,
      callbacks: [[index, BigInt(17 + index)]],
      final: expected,
    });
  }
}
console.log(JSON.stringify({ passed: true, cases: after.length }));
