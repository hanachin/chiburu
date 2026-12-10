import fs from 'node:fs';
import assert from 'node:assert/strict';
import {instantiate} from './runtime.mjs';
const bytes=fs.readFileSync(new URL('./results/rescue.wasm',import.meta.url));
let checks=0;
for(const asyncHost of [false,true]){
  const writes=[];
  const fail=()=>{throw Error('expected Host failure');};
  const {binding}=await instantiate(bytes,{asyncHost,services:{stdio:{read:asyncHost?async()=>fail():fail,write:bytes=>{writes.push(new TextDecoder().decode(bytes));return {ok:bytes.length};}}}});
  assert.equal(new TextDecoder().decode(await binding.callBytes(new Uint8Array())),'rescued');checks++;
  assert.deepEqual(writes,['ensure']);checks++;
}
console.log(JSON.stringify({passed:true,checks}));
