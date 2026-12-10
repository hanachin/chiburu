import fs from 'node:fs';
import assert from 'node:assert/strict';
const LIMIT=1048576;
async function load(path) {
 const module=await WebAssembly.compile(fs.readFileSync(path)), imports={};
 for(const i of WebAssembly.Module.imports(module))(imports[i.module]??={})[i.name]=()=>{throw Error('unexpected Host call');};
 return (await WebAssembly.instantiate(module,imports)).exports;
}
const paths=process.argv.slice(2),results=[];let checks=0;
const cases=[[0],[63,1,1],[64,1],[65],[65535,4,8],[65536,4,8],[65537,4,8],[4,65540,8],[400000,100000,500000],[LIMIT],[LIMIT-1,1],[LIMIT,1],[1,0xffffffff]];
for(const path of paths){
 const x=await load(path),rows=[];
 for(const chunks of cases){
  x.test_reset();let total=0,allocated=0,oldBase=0,expected=new Uint8Array(LIMIT),last;
  for(const n of chunks){
   const [p,error,base,size,capacity]=x.test_reserve(n);checks++;
   if(n>LIMIT-total){assert.equal(error,2);assert.equal(size,total);continue;}
   assert.equal(error,0);assert.equal(size,total+n);assert.ok(capacity>=size&&capacity<=LIMIT);
   assert.equal(p,base+total);
   assert.deepEqual(new Uint8Array(x.memory.buffer,base,total),expected.subarray(0,total));
   if(base!==oldBase){allocated+=capacity;oldBase=base;}
   const bytes=new Uint8Array(x.memory.buffer,p,n);for(let j=0;j<n;j++)bytes[j]=(total+j)*17%251;
   expected.set(bytes,total);total+=n;last={size,capacity,allocated};
  }
  rows.push({chunks,...last});
 }
 results.push({path,rows});
}
if(results.length===2){
 const before=results[0].rows,after=results[1].rows;
 for(const i of [0,1,2,3,4,5,6,7,9,10,11,12])assert.ok(after[i].allocated<=before[i].allocated,JSON.stringify(before[i].chunks));
 // Bulk growth is a tradeoff: retain a mixed-chunk regression as evidence.
 assert.ok(after[8].allocated>before[8].allocated);
 assert.ok(after[7].allocated<before[7].allocated);
}
console.log(JSON.stringify({passed:true,checks,results},null,2));
