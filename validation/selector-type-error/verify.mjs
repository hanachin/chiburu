import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import {createHash} from 'node:crypto';
import {resolve, join} from 'node:path';
import {pathToFileURL} from 'node:url';

const [releaseDir, wasmPath, contractPath, oraclePath] = process.argv.slice(2);
if (!oraclePath) throw Error('usage: verify.mjs release full.wasm application.json oracle.json');
const runtimeModule = name => {
  const hash = createHash('sha256').update('host/' + name + '.mjs').digest('hex').slice(0, 16);
  return import(pathToFileURL(join(resolve(releaseDir), 'vm', hash + '.mjs')));
};
const {instantiate} = await runtimeModule('uri-runtime');
const {encode, decode} = await runtimeModule('codec');
const contract = JSON.parse(await fs.readFile(contractPath)).operations[0];
const expected = JSON.parse(await fs.readFile(oraclePath));
const full = await WebAssembly.compile(await fs.readFile(wasmPath));
const decoder = new TextDecoder();
const encoder = new TextEncoder();

for (const [path, reference] of Object.entries(expected)) {
  const writes = [];
  const vm = await instantiate(full, {services:{stdio:{
    write(bytes) { writes.push(decoder.decode(bytes)); return {ok:bytes.length}; },
    read() { throw Error('unexpected Host read'); },
  }}});
  const request = encode(contract.params.request, {
    fields:[{name:'PATH_INFO',value:encoder.encode(path)}], body:new Uint8Array(),
  });
  try {
    const bytes = await vm.binding.callBytes(request);
    const reply = decode(contract.result.args[0], bytes);
    const headers = Object.fromEntries(reply.headers.map(h => [h.name, decoder.decode(h.value)]));
    assert.deepStrictEqual({status:reply.status, headers, body:decoder.decode(reply.body), writes}, reference);
  } catch (cause) {
    throw Error(path + ' with writes ' + JSON.stringify(writes), {cause});
  }
}
console.log(JSON.stringify({ruby_rescue_and_dispatch_cases:Object.keys(expected).length, oracle_match:true}));
