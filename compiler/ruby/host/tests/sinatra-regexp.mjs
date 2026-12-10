import fs from 'node:fs';
import assert from 'node:assert/strict';
import {createRegexpOperations} from '../regexp-algorithms.mjs';
import {toRegExpDetails,EmulatedRegExp} from 'oniguruma-to-es';
import {parse} from 'oniguruma-parser/parser';
const ops=createRegexpOperations(()=>toRegExpDetails,()=>({parse}),()=>EmulatedRegExp);
const rows=JSON.parse(fs.readFileSync(process.argv[2]));
let assertions=0;
for(const row of rows){
 const meta=ops.metadata(row.source,row.request_options??0);
 assert.deepEqual(meta[3],row.names);assert.deepEqual({...meta[4]},row.named_captures);assert.equal(meta[0],row.options);
 assert.deepEqual(ops.search(row.source,row.request_options??0,row.input,0),row.spans,row.source+' '+row.input);
 assert.equal(ops.test(row.source,row.request_options??0,row.input,0),row.test);
 assert.deepEqual(ops.split(row.source,row.request_options??0,row.input,-1,0,0)[0],row.split,row.source+' split '+row.input);
 assertions+=6;
}
// Other emulation modes still require their own contract.
const unsupported=createRegexpOperations(()=>()=>({pattern:'x',flags:'dg',options:{strategy:'not-supported'}}),()=>({parse}),()=>EmulatedRegExp);
assert.throws(()=>unsupported.test('x',0,'x',0),/emulation is unsupported/);
console.log(JSON.stringify({passed:rows.length,assertions:assertions+1}));
