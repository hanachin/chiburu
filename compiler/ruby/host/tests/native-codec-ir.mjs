import fs from 'node:fs';
import assert from 'node:assert/strict';
import {encode} from '../codec.mjs';
const module=await WebAssembly.compile(fs.readFileSync(process.argv[2]));
const imports={};
for(const i of WebAssembly.Module.imports(module))(imports[i.module]??={})[i.name]=()=>{throw Error('codec called Host');};
const instance=await WebAssembly.instantiate(module,imports);
const x=instance.exports;let checks=0;
function run(name,bytes,error=0){
 const p=x.alloc_input(bytes.length);new Uint8Array(x.memory.buffer).set(bytes,p);
 const [status,out,n]=x['test_'+name](p,bytes.length);
 assert.equal(status,error,name+': '+Buffer.from(bytes).toString('hex'));
 if(!error)assert.deepEqual(Buffer.from(x.memory.buffer,out,n),Buffer.from(bytes));
 checks++;
}
for(const [kind,values] of Object.entries({u8:[0,255],u32:[0,4294967295],s32:[-2147483648,-1,2147483647],s64:[-(1n<<60n),-1n,0n,(1n<<60n)-1n],f64:[-1.5,-0,1.5,Infinity,-Infinity,NaN],bool:[false,true],string:['','a\0b','沖縄']})){
 for(const v of values)run(kind,encode({kind},v));
 const bytes=encode({kind},values[0]);if(bytes.length)run(kind,bytes.slice(0,-1),3);
}
run('bytes',encode({kind:'list',args:[{kind:'u8'}]},new Uint8Array([0,255,1])));
run('list',encode({kind:'list',args:[{kind:'u32'}]},[0,4294967295,7]));
run('option',new Uint8Array([0]));run('option',new Uint8Array([2]),3);
run('bool',new Uint8Array([2]),3);
run('string',new Uint8Array([1,0,0,0,255]),3);
run('list',new Uint8Array([1,16,0,0]),3);
for(const v of [1n<<60n,-(1n<<60n)-1n]){const b=Buffer.alloc(8);b.writeBigInt64LE(v);run('s64',b,2);}
const record={kind:'record',fields:{x:{kind:'u32'},y:{kind:'string'}}};
run('record',encode(record,{x:7,y:'a\0b'}));
run('nested',encode({kind:'list',args:[{kind:'option',args:[record]}]},[null,{x:3,y:'沖縄'},null]));
run('u8',new Uint8Array([1,2]),3);
run('bytes',new Uint8Array([255,255,255,255]),3);
for(const [name,error] of Object.entries({integer_type:1,integer_range:2,negative_unsigned:2,bool_type:1,string_type:1,bytes_type:1,list_type:1,record_type:1,record_fields:3})){
 assert.equal(x['bad_'+name](),error,name);checks++;
}
const rb=encode(record,{x:7,y:'frozen'}),rp=x.alloc_input(rb.length);
new Uint8Array(x.memory.buffer).set(rb,rp);
assert.equal(x.record_key_frozen(rp,rb.length),1);checks++;
console.log(JSON.stringify({passed:true,checks,host_calls:0,scope:'actual typed IR round trips and malformed-wire rejection'}));
