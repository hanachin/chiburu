import fs from 'node:fs';
import assert from 'node:assert/strict';
import {bindHost} from './generated/binding.mjs';
const module=await WebAssembly.compile(fs.readFileSync(new URL('./results/wire.wasm',import.meta.url)));
const time={'now':()=>0,'local-epoch':()=>0,'local-offset':()=>0,'local-dst':()=>0};
let assertions=0;
async function run({asyncHost=false,fail=false,grow=false}={}){
  let instance;
  const data=Uint8Array.of(0,255,65);
  const wrap=f=>asyncHost?async(...a)=>{await Promise.resolve();return f(...a);}:f;
  const services={time,clock:{now:wrap(()=>({ok:123n}))},stdio:{
    read:wrap(n=>{assert.equal(n,8);assertions++;if(fail)throw Error('read failed');if(grow)instance.exports.memory.grow(1);return {ok:data};}),
    write:wrap(bytes=>{assert.deepEqual(bytes,data);assertions++;return {ok:bytes.length};})}};
  const binding=bindHost(module,services,{asyncHost});
  instance=await WebAssembly.instantiate(module,binding.imports);binding.attach(instance);
  if(fail){await assert.rejects(binding.callBytes(new Uint8Array()),/Guest exception/);assertions++;}
  else {const bytes=await binding.callBytes(new Uint8Array());assert.equal(Buffer.from(bytes).toString('hex'),'7b00000000000000030000000000000000ff41');assertions++;}
  await assert.rejects(binding.callBytes(new Uint8Array()),/one request/);assertions++;
}
await run();await run({grow:true});await run({fail:true});
await run({asyncHost:true,grow:true});await run({asyncHost:true,fail:true});
assert(!WebAssembly.Module.imports(module).some(i=>i.module==='tiny_host'));assertions++;
assert(!WebAssembly.Module.exports(module).some(e=>['new_string','new_array','new_hash','app_call'].includes(e.name)));assertions++;
assert.throws(()=>bindHost(module,{}),/missing Host operation/);assertions++;
console.log(JSON.stringify({assertions,checks:['typed bytes','binary fidelity','memory growth','JSPI','throw and reject','single use','no legacy import','no Ruby constructors']}));
