import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import path from 'node:path';
import {pathToFileURL} from 'node:url';
const dir = path.resolve(process.argv[2], 'read_only/static/release');
const {instantiate} = await import(pathToFileURL(path.join(dir, 'app.mjs')));
const module = async name => WebAssembly.compile(await readFile(path.join(dir, name)));
let loads = 0;
const app = await instantiate(await module('app.wasm'), {
  loadFullVM() { loads++; return module('full.wasm'); },
});
assert.equal(loads, 0);
for (const [method, expected, count] of [['upcase', '-40//ADA?', 0], ['to_s', '-40//Ada?', 1]]) {
  const reply = await app.call({PATH_INFO:'/Ada', HTTP_X_METHOD:method});
  assert.equal(reply.status, 200);
  assert.equal(new TextDecoder().decode(reply.body), expected);
  assert.equal(loads, count);
}
console.log(JSON.stringify({readOnlyArray:true, startupLoads:0, upcaseLoads:0, toStringLoads:1}));
