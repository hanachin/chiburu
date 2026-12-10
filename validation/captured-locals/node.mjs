import fs from 'node:fs/promises';
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {verify} from './verify.mjs';
const read = name => fs.readFile(new URL(name,import.meta.url));
const [caller,full,plan,contract,tests,wat] = await Promise.all(
  ['caller.wasm','full.wasm','plan.json','application.json','cases.json','caller.wat'].map(read));
const methods = JSON.parse(plan).methods;
assert.equal(createHash('sha256').update(caller).digest('hex'), JSON.parse(plan).aot_sha256);
const bodies = wat.toString().split(/\(func \(export "run_\d+"\)/).slice(1);
assert.equal(bodies.length, methods.length);
for (const [i, body] of bodies.entries()) {
  const slots = [...body.matchAll(/\(call \$(put|get) \(i32.const (\d+)\)/g)].map(m => [m[1], Number(m[2])]);
  assert.deepEqual(slots,methods[i].transfers);
}
console.log(JSON.stringify(await verify(await WebAssembly.compile(caller), await WebAssembly.compile(full),
  plan.toString(), JSON.parse(contract), JSON.parse(tests))));
