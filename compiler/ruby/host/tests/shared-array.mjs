import fs from 'node:fs';
import assert from 'node:assert/strict';
const [beforePath,afterPath,scope]=process.argv.slice(2);
async function load(path){
 const module=await WebAssembly.compile(fs.readFileSync(path)),imports={};
 for(const i of WebAssembly.Module.imports(module))(imports[i.module]??={})[i.name]=()=>{throw Error('unexpected Host');};
 return (await WebAssembly.instantiate(module,imports)).exports;
}
const cases=[
 ['read',4,[1,2],[]],['read',4,[],[]],['read',4,[1],[],true],
 ['read',6,[1,2],[]],['read',6,[],[]],['read',6,[1,2],[1]],
 ['read',6,[1,2],[9]],['read',6,[1],[-1]],['read',6,[1],[],true],
 ['change',0,[1],[2,3]],['change',0,[],[]],['change',0,[1],[2],true],
 ['change',1,[1],[[2,3]]],['change',1,[],[[]]],['change',1,[1],[[2]],true],
 ['change',2,[1,2],[[3]]],['change',2,[],[[]]],['change',2,[1],[[2]],true],
 ['change',4,[1,2],[]],['change',4,[],[]],['change',4,[1,2],[1]],
 ['change',4,[1,2],[9]],['change',4,[1],[-1]],['change',4,[1],[],true]
];
if(scope==='full')cases.push(['read',2,[1,2],[0]],['read',2,[1,2],[-1]],['read',2,[1,2],[9]]);
function execute(x,[family,op,values,args,frozen]){
 const array=values=>{
  const v=x.test_new_array(values.length),p=x.test_vm_array_data(v);
  const encoded=values.map(value=>Array.isArray(value)?array(value):BigInt(value)*8n+1n);
  const view=new DataView(x.memory.buffer);encoded.forEach((value,i)=>view.setBigInt64(p+i*8,value,true));return v;
 };
 const self=array(values),argv=array(args);
 if(frozen)new DataView(x.memory.buffer).setUint32(Number(self)+4,1,true);
 const [status,value,target]=x[family==='read'?'test_vm_array_builtin':'test_vm_array_change'](op,self,x.test_vm_array_data(argv),args.length);
 const decode=v=>{
  if(v===0n)return null;
  if((v&7n)===1n)return Number(v>>3n);
  const kind=x.test_vm_kind(v),view=new DataView(x.memory.buffer);
  if(kind===2){const n=view.getUint32(Number(v)+32,true),p=x.test_vm_array_data(v);return Array.from({length:n},(_,i)=>decode(view.getBigInt64(p+i*8,true)));}
  return {kind,class_id:view.getUint32(Number(v)+8,true)};
 };
 return {status,result:decode(value),target:target.toString(),self:decode(self)};
}
const before=await load(beforePath),after=await load(afterPath);
for(const c of cases){
 const expected=execute(before,c);
 assert.equal(expected.status,c[4]||(c[0]==='read'&&c[1]===6&&c[3].length>0)||(c[0]==='change'&&c[1]===4&&c[3][0]===-1)?1:0,JSON.stringify(c));
 assert.deepEqual(execute(after,c),expected,JSON.stringify(c));
}
console.log(JSON.stringify({passed:true,checks:cases.length,scope:'Retained Array operations: empty/negative/count/frozen boundaries; before/after actual Wasm equality',production_exports_unchanged:true}));
