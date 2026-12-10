// Diagnostic only: this exposes a known unresolved scope failure. It is not a passing conformance test.
import fs from 'node:fs';
import assert from 'node:assert/strict';
import {bindHost} from '../generated/binding.mjs';
import {createRegexpService} from '../regexp-service.mjs';
import {createJSONService} from '../json-service.mjs';
for(const path of process.argv.slice(2)){
 const module=await WebAssembly.compile(fs.readFileSync(path));
 const host=bindHost(module,{time:{now:()=>0,'local-epoch':()=>0,'local-offset':()=>0,'local-dst':()=>0},regexp:createRegexpService(),json:createJSONService()});
 host.attach(await WebAssembly.instantiate(module,host.imports));
 const output=JSON.parse(new TextDecoder().decode(await host.callBytes(new Uint8Array())));
 assert.deepEqual(output,{error:'inner backref'});
 console.log(JSON.stringify({path,known_unresolved_failure:output.error}));
}
