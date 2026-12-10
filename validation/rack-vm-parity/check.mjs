import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import path from 'node:path';
import {pathToFileURL} from 'node:url';

const dir=path.resolve(process.argv[2],"static/reference");
const {instantiate}=await import(pathToFileURL(path.join(dir,"app.mjs")));
const services={stdio:{
  read(){throw Error("unexpected read");},
  write(bytes){
    assert.equal(new TextDecoder().decode(bytes),"probe");
    return {err:"Host fixture failure"};
  }
}};
const app=await instantiate(await fs.readFile(path.join(dir,"app.wasm")),{services});
const paths=Array.from({length:12},(_,index)=>"/"+index);
const replies=await Promise.all(paths.map(PATH_INFO=>app.call({PATH_INFO,QUERY_STRING:"日本語& value"})));
for(const [i,r] of replies.entries()){
  assert.equal(r.status,200);
  assert.equal(new TextDecoder().decode(r.body),`true|true|${paths[i]}|日本語|ASCII-8BIT|value|2|:||true`);
}
const failure=await app.call({PATH_INFO:"/host-error"});
assert.equal(failure.status,200);
assert.equal(new TextDecoder().decode(failure.body),"Host fixture failure/true");
console.log(JSON.stringify({hostException:true,isolatedRequests:paths.length,regexOffset:true,matchState:true,binarySplit:true,savedFiberIdentity:true}));
