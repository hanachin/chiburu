import fs from 'node:fs';
import assert from 'node:assert/strict';
import {instantiate} from './runtime.mjs';
const {binding}=await instantiate(fs.readFileSync(new URL('./results/regexp-native.wasm',import.meta.url)));
const output=JSON.parse(new TextDecoder().decode(await binding.callBytes(new Uint8Array())));
assert.deepEqual(output,{match:true,split:['a','b','c']});
console.log(JSON.stringify({passed:true,output}));
