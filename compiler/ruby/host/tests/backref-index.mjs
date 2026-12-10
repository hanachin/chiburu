import fs from 'node:fs';
import assert from 'node:assert/strict';
const prefix=process.argv[2];
const modules=await Promise.all(['old','indexed'].map(async name=>(await WebAssembly.instantiate(fs.readFileSync(`${prefix}-${name}.wasm`))).instance.exports));
const seen=modules.map(()=>new Map());let checks=0;
const touch=(key)=>{
 key>>>=0;
 for(let j=0;j<modules.length;j++){
  const ex=modules[j],p=ex.lookup(key),view=new DataView(ex.memory.buffer);
  assert.equal(view.getUint32(p+4,true),key);
  if(seen[j].has(key)){
   assert.equal(p,seen[j].get(key));
   assert.equal(view.getUint32(p+8,true),(key^0x12345678)>>>0);
   assert.equal(view.getUint32(p+12,true),(key^0x87654321)>>>0);
   assert.equal(view.getBigUint64(p+16,true),BigInt(key)*13n);
  }else{
   assert.equal(view.getUint32(p+8,true),0);assert.equal(view.getUint32(p+12,true),key);assert.equal(view.getBigUint64(p+16,true),0n);
   seen[j].set(key,p);
   view.setUint32(p+8,key^0x12345678,true);view.setUint32(p+12,key^0x87654321,true);view.setBigUint64(p+16,BigInt(key)*13n,true);
  }
 }
 checks++;
};
// Include zero, negative i32 bit patterns, deliberate initial-table collisions,
// several resizes, then references back into older records with mutated state.
[0,1,0xffffffff,0x80000000].forEach(touch);
for(let i=0;i<1600;i++)touch(i*8192);
let seed=17;for(let i=0;i<8000;i++){seed=(Math.imul(seed,1664525)+1013904223)>>>0;touch(seed);}
for(const key of [...seen[0].keys()].reverse())touch(key);
const lists=modules.map(ex=>{const v=new DataView(ex.memory.buffer),out=[];let p=ex.head.value;while(p){out.push(v.getUint32(p+4,true));p=v.getUint32(p,true);assert.ok(out.length<=seen[0].size);}return out;});
assert.deepEqual(lists[0],lists[1]);assert.equal(lists[0].length,seen[0].size);
console.log(JSON.stringify({passed:true,lookups:checks,uniqueFrames:seen[0].size,canonicalList:'identical',state:'preserved across collisions and resize'}));
