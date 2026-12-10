import fs from 'node:fs';
import assert from 'node:assert/strict';
import {encode,decode} from '../codec.mjs';
import contract from '../generated/application.json' with {type:'json'};
const module=await WebAssembly.compile(fs.readFileSync(process.argv[2]));
const operation=contract.operations[0],text=new TextEncoder();let checks=0;
for(const scenario of [
 {path:'/clock',bytes:new Uint8Array(1)},
 {path:'/clock',bytes:new Uint8Array(9)},
 {path:'/clock',bytes:new Uint8Array(1),async:true},
 {path:'/regexp',bytes:new Uint8Array(0)},
 {path:'/json',bytes:Uint8Array.of(1,16,0,0)},
 {path:'/d1',bytes:new Uint8Array(0)},
 {path:'/failure',bytes:Uint8Array.of(2),ensure:true},
 {path:'/failure',bytes:text.encode('expected failure'),hostError:true,rescued:true}
]){
 let instance,writes=0;const imports={};
 const frame=(bytes,status=0)=>{const p=instance.exports.alloc_input(bytes.length);new Uint8Array(instance.exports.memory.buffer).set(bytes,p);return [status,p,bytes.length];};
 for(const i of WebAssembly.Module.imports(module)){
  let fn=i.module.includes('/time@') ? ()=>0 : ()=>{
   if(i.module.includes('/stdio@')&&i.name==='write'){
    writes++;const bytes=new Uint8Array(4);new DataView(bytes.buffer).setUint32(0,6,true);return frame(bytes);
   }
   return frame(scenario.bytes,scenario.hostError?1:0);
  };
  (imports[i.module]??={})[i.name]=scenario.async&&!i.module.includes('/time@') ? new WebAssembly.Suspending(async(...args)=>fn(...args)) : fn;
 }
 instance=await WebAssembly.instantiate(module,imports);
 const bytes=encode(operation.params.request,{fields:[{name:'PATH_INFO',value:text.encode(scenario.path)},{name:'PAYLOAD',value:text.encode('123okinawa456')}],body:new Uint8Array()});
 const p=instance.exports.alloc_input(bytes.length);new Uint8Array(instance.exports.memory.buffer).set(bytes,p);
 const call=WebAssembly.promising(instance.exports.wit_call);
 const [status,out,n]=await call(p,bytes.length);
 if(scenario.rescued){
  assert.equal(status,0);const response=decode(operation.result.args[0],new Uint8Array(instance.exports.memory.buffer,out,n));
  assert.equal(response.status,200);assert.equal(new TextDecoder().decode(response.body),'rescued');assert.equal(writes,1);
 }else assert.equal(status,1,scenario.path);
 if(scenario.ensure)assert.equal(writes,1,'ensure runs for malformed response');
 assert.equal((await call(p,bytes.length))[0],1,'single-use entry');checks++;
}
console.log(JSON.stringify({passed:true,checks,scope:'selected release: malformed Host replies, JSPI, rescue/ensure and single-use entry'}));
