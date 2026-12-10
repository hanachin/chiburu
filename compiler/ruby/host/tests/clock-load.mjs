// Resource-load measurement only; clock-retention.mjs separately enforces import deletion.
import fs from 'node:fs';
import assert from 'node:assert/strict';
import {instantiate} from '../../chiburu/host-wit.mjs';
const runtime=await instantiate(fs.readFileSync(process.argv[2]),{asyncHost:true,services:{clock:{now:()=>({ok:12345n})}}});
const response=await runtime.call({PATH_INFO:'/'});
assert.equal(response.status,200);assert.equal(new TextDecoder().decode(response.body),'12345');
console.log(JSON.stringify({runtime_passed:true,interfaces:runtime.interfaces,scope:'JS load measurement; no claim of unused Wasm import deletion'}));
