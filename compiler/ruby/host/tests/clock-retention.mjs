import fs from 'node:fs';
import assert from 'node:assert/strict';
import {instantiate} from '../../chiburu/host-wit.mjs';
const [prefix]=process.argv.slice(2);
const module=await WebAssembly.compile(fs.readFileSync(prefix+'.wasm'));
const imports=WebAssembly.Module.imports(module);
const interfaces=[...new Set(imports.map(x=>x.module.split('/')[1].split('@')[0]))].sort();
const host=await instantiate(module,{asyncHost:true,services:{
  clock:{now:()=>({ok:12345n})},
  stdio:{read:()=>({ok:null}),write:bytes=>({ok:bytes.length})}
}});
const response=await host.call({PATH_INFO:'/'});
assert.equal(response.status,200);
assert.equal(new TextDecoder().decode(response.body),'12345');
const unused=interfaces.filter(name=>name!=='clock');
const result={runtime_passed:true,interfaces,imports,
  unused_interface_deletion_passed:unused.length===0,
  retained_unused_interfaces:unused,
  note:'Runtime success and unused-operation deletion are separate acceptance criteria.'};
fs.writeFileSync(prefix+'.acceptance.json',JSON.stringify(result,null,2)+'\n');
console.log(JSON.stringify(result));
assert.equal(unused.length,0,'Clock-only build retains unused Host interfaces');
