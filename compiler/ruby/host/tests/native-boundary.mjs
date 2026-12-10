import fs from 'node:fs';
import assert from 'node:assert/strict';
const module=await WebAssembly.compile(fs.readFileSync(new URL('../results/wire.wasm',import.meta.url)));
let checks=0;
for(const scenario of ['truncated-clock','bad-option','trailing-clock','bad-status','pointer-overflow','frame-limit','async-truncated']){
 let instance;const imports={};
 const frame=bytes=>{const p=instance.exports.alloc_input(bytes.length);new Uint8Array(instance.exports.memory.buffer).set(bytes,p);return [0,p,bytes.length];};
 for(const i of WebAssembly.Module.imports(module)){
  let fn;
  if(i.module.includes('/time@'))fn=()=>0;
  else fn=()=>{
   if(i.module.includes('/clock@')){
    if(scenario==='bad-status')return [2,0,0];
    if(scenario==='pointer-overflow')return [0,0xffffffff,8];
    if(scenario==='frame-limit')return [0,0,1048577];
    const n=scenario==='bad-option'?8:scenario==='trailing-clock'?9:1;
    return frame(new Uint8Array(n));
   }
   if(i.name==='read')return frame(Uint8Array.of(2));
   throw Error('unexpected import '+i.module+'/'+i.name);
  };
  (imports[i.module]??={})[i.name]=scenario==='async-truncated' && !i.module.includes('/time@') ? new WebAssembly.Suspending(async(...args)=>fn(...args)) : fn;
 }
 instance=await WebAssembly.instantiate(module,imports);
 const call=WebAssembly.promising(instance.exports.wit_call);
 if(['bad-status','pointer-overflow','frame-limit'].includes(scenario))await assert.rejects(call(0,0),WebAssembly.RuntimeError);
 else assert.equal((await call(0,0))[0],1,scenario);
 checks++;
}
console.log(JSON.stringify({passed:true,checks,scope:'actual Guest native codecs reject malformed Host replies including JSPI'}));
