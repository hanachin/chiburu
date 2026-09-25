import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import {pathToFileURL} from 'node:url';

// Run after test/integration/test-routes-build.rb required.
const root=path.resolve(process.argv[2]||'.build/routes-focus-app');
const local=name=>pathToFileURL(path.join(root,name)).href;
const {loadApp}=await import(local('bridge.mjs'));
const {createWorkerHandler}=await import(local('worker-runtime.mjs'));
const {default:routeMatch}=await import(local('app/routes.mjs'));
const handlers=[await loadApp(),...['app/app','.build/app-original'].map(base=>
  createWorkerHandler(new WebAssembly.Module(fs.readFileSync(path.join(root,base+'.wasm'))),
    fs.readFileSync(path.join(root,base+'.mrb')),{routeMatch}))];
const name='猫'.repeat(24_000);
let requests=0;
for(const fetch of handlers){
  const form=new FormData();form.append('name',name);
  for(const options of [
    {headers:{'content-type':'application/json'},body:JSON.stringify({name})},
    {body:new URLSearchParams({name})},
    {body:form},
  ]){
    const response=await fetch(new Request('https://example.test/users/42',{method:'POST',...options}));
    assert.equal(response.status,201);
    assert.equal(await response.text(),'42:'+name);
    requests++;
  }
}
console.log(JSON.stringify({requests,text_bytes:Buffer.byteLength(name),passed:true}));
