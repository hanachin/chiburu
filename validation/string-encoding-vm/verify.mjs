import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import path from 'node:path';
import {pathToFileURL} from 'node:url';
import {createHash} from 'node:crypto';

const [release, wasm, contract, casesPath] = process.argv.slice(2);
if (!casesPath) throw Error('usage: verify.mjs release full.wasm application.json cases.json');
const load = name => {
  const id = createHash('sha256').update('host/'+name+'.mjs').digest('hex').slice(0,16);
  return import(pathToFileURL(path.resolve(release,'vm',id+'.mjs')));
};
const {instantiate} = await load('uri-runtime');
const {encode,decode} = await load('codec');
const operation = JSON.parse(await fs.readFile(contract)).operations[0];
const full = await WebAssembly.compile(await fs.readFile(wasm));
const cases = JSON.parse(await fs.readFile(casesPath));
const decoder = new TextDecoder();
const failures = [];
for (const test of cases) {
  const fields = Object.entries(test.request).map(([name,hex])=>({name,value:Buffer.from(hex,'hex')}));
  try {
    const vm = await instantiate(full,{services:{stdio:{read(){throw Error('unexpected read')},write(){throw Error('unexpected write')}}}});
    const payload = encode(operation.params.request,{fields,body:new Uint8Array()});
    const reply = decode(operation.result.args[0],await vm.binding.callBytes(payload));
    const actual = {status:reply.status,headers:Object.fromEntries(reply.headers.map(h=>[h.name,decoder.decode(h.value)])),hex:Buffer.from(reply.body).toString('hex')};
    const expected = {status:test.status,headers:test.headers,hex:test.hex};
    assert.deepStrictEqual(actual,expected);
  } catch (error) {
    failures.push({request:test.request,error:error.message});
  }
}
console.log(JSON.stringify({cases:cases.length,failed:failures.length,failures}));
if (failures.length) process.exitCode=1;
