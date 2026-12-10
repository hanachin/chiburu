import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { join } from "node:path";

const [directory] = process.argv.slice(2);
assert(directory, "supply the directory containing the test Wasm files");

for (const fixture of [
  { name: "temporaries", expected: [[29, 8, 90, 0], [51, 8, 90, 0]] },
  { name: "returned", expected: [[7, 3, 5, 50], [11, 3, 9, 50]] },
]) {
  for (const mode of ["original", "transport"]) {
    const path = join(directory, `${fixture.name}-${mode}.wasm`);
    const { instance } = await WebAssembly.instantiate(await readFile(path));
    assert.deepEqual([instance.exports.wit_call(1), instance.exports.wit_call(0)], fixture.expected);
    if (fixture.name === "temporaries") {
      assert.equal(instance.exports.visible.value, 4);
    }
  }
}
console.log("Local, parameter and result transport preserve four calls and persistent values.");

const wide = await readFile(join(directory, "wide-initial-zeroes.wasm"));
for (const [take, sum] of [[0, 0], [1, 1001]]) {
  const { instance } = await WebAssembly.instantiate(wide);
  assert.deepEqual(instance.exports.wit_call(take), [0, sum, 0]);
  assert.deepEqual(instance.exports.wit_call(take), [1, 0, 0]);
}
console.log("1,001 optional host results preserve zeroes, writes and the request guard.");

const loop = await WebAssembly.instantiate(await readFile(join(directory, "loop-carried-host-result.wasm")));
assert.deepEqual(loop.instance.exports.wit_call(), [0, 21, 0]);
console.log("The second loop iteration sees the value written on the first.");
