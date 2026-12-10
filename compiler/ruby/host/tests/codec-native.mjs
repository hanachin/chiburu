import fs from 'node:fs';
import assert from 'node:assert/strict';
import {instantiate} from '../../chiburu/host-wit.mjs';
const path=process.argv[2]??new URL('../results/codec-native.wasm',import.meta.url);
const host=await instantiate(fs.readFileSync(path),{asyncHost:true});
const response=await host.call({PATH_INFO:'/'});
const body=new TextDecoder().decode(response.body);
assert.equal(response.status,200,body);assert.equal(body,'52 codec checks passed');
console.log(JSON.stringify({passed:true,checks:52,scope:'actual Guest fixed-width codecs, integer bounds, malformed tags/UTF-8, truncated input, record fields, list limit'}));
