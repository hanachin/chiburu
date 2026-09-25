import {test} from 'node:test';
import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import {mkdtempSync,rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';

test('D1 backend runs CRUD through local Cloudflare workerd',{skip:process.env.CHIBURU_D1_INTEGRATION!=='1'},async()=>{
 const state=mkdtempSync(join(tmpdir(),'chiburu-d1-'));
 const wrangler='node_modules/.bin/wrangler',config='test/d1-integration.wrangler.toml';
 try{
  const stop=child=>{try{process.kill(-child.pid,'SIGTERM');}catch{child.kill('SIGTERM');}};
  const schema=spawn(wrangler,['d1','execute','chiburu-d1-integration','--local','--file','examples/d1-articles/schema.sql','--config',config,'--persist-to',state],{detached:true,stdio:['ignore','pipe','pipe']});
  let schemaOutput='';
  await new Promise((resolve,reject)=>{
   const timer=setTimeout(()=>reject(Error(schemaOutput||'D1 schema setup timed out')),20000);
   const read=chunk=>{schemaOutput+=chunk;if(schemaOutput.includes('executed successfully')){clearTimeout(timer);stop(schema);resolve();}};
   schema.stdout.on('data',read);schema.stderr.on('data',read);schema.on('error',reject);
  });
  const port=32000+Math.floor(Math.random()*1000);
  const server=spawn(wrangler,['dev','--config',config,'--ip','127.0.0.1','--port',String(port),'--persist-to',state],{detached:true,stdio:['ignore','pipe','pipe']});
  let output='';server.stdout.on('data',chunk=>output+=chunk);server.stderr.on('data',chunk=>output+=chunk);
  try{
   let response;
   for(let i=0;i<80;i++){
    try{response=await fetch(`http://127.0.0.1:${port}/`);break;}catch{await new Promise(resolve=>setTimeout(resolve,100));}
   }
   assert.ok(response,output);
   assert.equal(response.status,200,await response.text());
   const result=await response.json();
   assert.equal(result.created.changes,1);
   assert.deepEqual(result.rows,[{id:result.created.last_row_id,title:'Updated',body:'D1'}]);
   assert.deepEqual(result.removed,{changes:1});
  } finally {stop(server);}
 } finally {rmSync(state,{recursive:true,force:true});}
});
