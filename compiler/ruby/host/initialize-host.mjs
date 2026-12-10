import fs from 'node:fs';
import {contract} from './generated/binding.mjs';
import {encode,decode} from './codec.mjs';
import {createRegexpService} from './regexp-service.mjs';
const operations=contract.operations.filter(o=>o.interface==='regexp');
const service=createRegexpService(),maxBytes=1048576;
function execute(op,bytes){
 if(!op)throw Error('unsupported initialization Host operation');
 const request=decode({kind:'record',fields:op.params},new Uint8Array(bytes));
 const result=service[op.name](...Object.values(request));
 if(!Object.hasOwn(result,'ok'))throw Error(result.err);
 return encode(op.result.args[0],result.ok);
}
function readExact(length,allowEOF=false){
 const result=Buffer.alloc(length);let used=0;
 while(used<length){const n=fs.readSync(0,result,used,length-used,null);if(!n){if(!used&&allowEOF)return null;throw Error('short typed request');}used+=n;}
 return result;
}
function writeAll(bytes){let used=0;while(used<bytes.length)used+=fs.writeSync(1,bytes,used,bytes.length-used);}
try {
 if(process.argv[2]==='--server'){
  while(true){
   const header=readExact(8,true);if(header===null)break;
   const index=header.readUInt32LE(0),length=header.readUInt32LE(4);
   if(length>maxBytes)throw Error('initialization Regexp request limit');
   const request=readExact(length);let status=0,result;
   try{result=execute(operations[index],request);}catch(error){status=1;result=new TextEncoder().encode(String(error.message).slice(0,maxBytes/4));}
   if(result.length>maxBytes)throw Error('initialization Regexp response limit');
   const response=Buffer.alloc(8);response.writeUInt32LE(status,0);response.writeUInt32LE(result.length,4);
   writeAll(response);writeAll(result);
  }
 }else process.stdout.write(execute(operations.find(o=>o.name===process.argv[2]),fs.readFileSync(0)));
} catch(error){process.stderr.write(String(error.message));process.exitCode=1;}
