import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {once} from 'node:events';
import {createServer} from '../server.mjs';
const [root]=process.argv.slice(2);
const replies=[];
for(const variant of ['original','published']){
 const dataDir=fs.mkdtempSync(path.join(os.tmpdir(),'focus-integrated-'));
 const app=await createServer({wasmPath:path.join(root,variant==='original'?'.build/app-original.wasm':'app/app.wasm'),bytecodePath:path.join(root,variant==='original'?'.build/app-original.mrb':'app/app.mrb'),dataDir,log:()=>{}});
 const rows=[];
 try{
  app.server.listen(0,'127.0.0.1');await once(app.server,'listening');
  for(const [method,url,body] of [['GET','/'],['POST','/echo','hello'],['HEAD','/'],['GET','/close'],['GET','/body-error'],['GET','/raise'],['GET','/invalid'],['GET','/']]){
   const res=await fetch(`http://127.0.0.1:${app.server.address().port}${url}`,{method,...(body?{body}:{})});
   rows.push({status:res.status,headers:[...res.headers].filter(([k])=>!['date','connection','keep-alive','transfer-encoding','content-length'].includes(k)),body:await res.text()});
  }
 }finally{await app.close();fs.rmSync(dataDir,{recursive:true,force:true});}
 replies.push(rows);
}
assert.deepEqual(replies[1],replies[0]);
console.log(JSON.stringify({passed:true,httpRequests:16}));
