import assert from 'node:assert/strict';
import fs from 'node:fs';
import {createWorkerHandler} from './worker-runtime.mjs';

const module=await WebAssembly.compile(fs.readFileSync(new URL('./tests/rack-app.wasm',import.meta.url)));
const bytecode=new Uint8Array(fs.readFileSync(new URL('./tests/rack-app.mrb',import.meta.url)));
const fetch=createWorkerHandler(module,bytecode,{log:()=>{}});
let count=0;
async function check(name,fn){try{await fn();count++;}catch(error){error.message=name+': '+error.message;throw error;}}
function request(path,options={}){
 const value=new Request(`https://rack.example:8443${path}`,options);
 Object.defineProperty(value,'cf',{value:{httpProtocol:'HTTP/2'},configurable:true});
 return value;
}
const call=(path,options)=>fetch(request(path,options));
await check('Rack tuple and middleware',async()=>{const response=await call('/');assert.equal(response.status,200);assert.equal(response.headers.get('x-middleware'),'yes');assert.equal(await response.text(),'hello rack');});
await check('Rack environment',async()=>{const response=await call('/env?q=a%20b',{method:'POST',headers:{'content-type':'text/plain','content-length':'1','x-test':'present'},body:'x'});assert.equal(response.status,200);const rows=(await response.text()).split('\n');assert.equal(rows[0],'POST');assert.equal(rows[1],'');assert.equal(rows[2],'/env');assert.equal(rows[3],'q=a%20b');assert.equal(rows[4],'rack.example');assert.equal(rows[5],'8443');assert.equal(rows[6],'HTTP/2');assert.equal(rows[7],'https');assert.equal(rows[8],'text/plain');assert.equal(rows[9],'1');assert.equal(rows[10],'present');assert.equal(rows[11],'<nil>');});
await check('204 empty response',async()=>{const response=await call('/empty');assert.equal(response.status,204);assert.equal(await response.text(),'');});
fs.mkdirSync(new URL('./results',import.meta.url),{recursive:true});fs.writeFileSync(new URL('./results/rack.json',import.meta.url),JSON.stringify({tests:count,all_pass:true,host:'cloudflare-worker'})+'\n');
console.log(JSON.stringify({rack_tests:count,all_pass:true,host:'cloudflare-worker'}));
