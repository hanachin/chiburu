import fs from 'node:fs';
import assert from 'node:assert/strict';
const module=await WebAssembly.compile(fs.readFileSync(process.argv[2])),imports={};
for(const i of WebAssembly.Module.imports(module))(imports[i.module]??={})[i.name]=()=>{throw Error('unexpected Host');};
const x=(await WebAssembly.instantiate(module,imports)).exports;
const rows=[];let checks=0;
for(const n of [0,1,63,64,65,65535,65536,65537,1048520]){
 x.test_reset();const [p,error]=x.test_reserve(n);assert.equal(error,0);
 const expected=Uint8Array.from({length:n},(_,i)=>i*17%251);
 new Uint8Array(x.memory.buffer,p,n).set(expected);
 const h0=x.test_heap(),copy=x.test_copy(),h1=x.test_heap();
 const [status,value,target]=x.test_finish(),h2=x.test_heap();
 assert.equal(status,0);assert.equal(target,0n);
 const v=Number(value),view=new DataView(x.memory.buffer);
 assert.equal(view.getUint32(v,true),1);assert.equal(view.getUint32(v+4,true),2);
 assert.equal(view.getUint32(v+32,true),n);assert.equal(view.getUint32(v+36,true),n);
 assert.equal(x.test_string_data(value),p);
 assert.deepEqual(new Uint8Array(x.memory.buffer,p,n),expected);
 assert.deepEqual(new Uint8Array(x.memory.buffer,x.test_string_data(copy),n),expected);
 assert.equal(h2-h1,48);assert.ok(h2-h1<=h1-h0);
 // Ownership is moved: a later reserve cannot overwrite the returned bytes,
 // even if a caller forgets reset. Normal calls reset before encoding.
 const [next,e,,size]=x.test_reserve(16);assert.equal(e,0);assert.equal(size,16);
 new Uint8Array(x.memory.buffer,next,16).fill(255);
 assert.deepEqual(new Uint8Array(x.memory.buffer,p,n),expected);
 x.test_reset();const [next2]=x.test_reserve(80);new Uint8Array(x.memory.buffer,next2,80).fill(254);
 assert.deepEqual(new Uint8Array(x.memory.buffer,p,n),expected);
 if(n){
  assert.equal(x.test_string_setbyte(value,123n*8n+1n)[0],0);
  assert.equal(new Uint8Array(x.memory.buffer,x.test_string_data(value),n)[0],123);
  assert.deepEqual(new Uint8Array(x.memory.buffer,x.test_string_data(copy),n),expected);checks++;
  const shared=x.test_string_share(value);
  assert.equal(x.test_string_setbyte(value,124n*8n+1n)[0],0);
  assert.equal(new Uint8Array(x.memory.buffer,x.test_string_data(shared),n)[0],123);
  assert.equal(new Uint8Array(x.memory.buffer,x.test_string_data(value),n)[0],124);checks++;
 }
 rows.push({length:n,copy_allocation:h1-h0,owned_allocation:h2-h1,saved:h1-h0-(h2-h1)});checks++;
}
for(const n of [1048521,1048576]){
 x.test_reset();x.test_reserve(n);
 assert.throws(()=>x.test_copy(),WebAssembly.RuntimeError);
 assert.throws(()=>x.test_finish(),WebAssembly.RuntimeError);checks++;
}
console.log(JSON.stringify({passed:true,checks,rows},null,2));
