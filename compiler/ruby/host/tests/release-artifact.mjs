import fs from 'node:fs';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
const prefix=process.argv[2],manifest=JSON.parse(fs.readFileSync(prefix+'.manifest.json'));
const proof=manifest.body_release,snapshot=JSON.parse(fs.readFileSync(prefix+'.snapshot.json'));
if(process.argv.includes('--require-shared-array')){
 assert.deepEqual(Object.keys(manifest.selector_pruning.shared_function_domains).sort(),['$vm_array_builtin','$vm_array_change']);
 assert.equal(manifest.selector_pruning.fixed_point.converged,true);
}
const sha=bytes=>createHash('sha256').update(bytes).digest('hex');
assert.equal(manifest.deletion_authority,true);assert.equal(proof.applied,true);
assert.equal(proof.selector_transfer.complete,true,JSON.stringify(proof.selector_transfer));
if(process.argv.includes('--require-fresh')||proof.fresh_emitter){
 assert.equal(proof.fresh_emitter?.applied,true);
 assert.equal(proof.fresh_emitter.metadata_identical,true);
 assert.equal(proof.fresh_emitter.reference_sharing_and_frozen_flags_checked,true);
 assert.equal(proof.fresh_emitter.state_restored_from_serialization,false);
 assert.equal(proof.final_selector_transfer?.complete,true);
}
assert.equal(proof.raw_entry_semantics_unchanged,true);assert.equal(proof.metadata_unchanged,true);assert.equal(manifest.sparse_data.image_identical,true);
assert.equal(proof.removed_irep_bodies.length+proof.retained_irep_bodies.length,snapshot.ireps.length);
assert.equal(new Set([...proof.removed_irep_bodies,...proof.retained_irep_bodies]).size,snapshot.ireps.length);
assert.equal(sha(fs.readFileSync(prefix+'.wat')),proof.emitted_wat_sha256);
const currentRoot=fileURLToPath(new URL('../../',import.meta.url));
const suffix='/host/release.rb';
const releasePaths=Object.keys(proof.source_sha256).filter(name=>name.endsWith(suffix));
assert.equal(releasePaths.length,1,'one recorded compiler root required');
const recordedRoot=releasePaths[0].slice(0,-suffix.length);
for(const [name,digest] of Object.entries(proof.source_sha256)){
 assert(name.startsWith(recordedRoot+'/'),'source outside recorded compiler root');
 const relative=name.slice(recordedRoot.length+1),local=path.resolve(currentRoot,relative);
 assert(local.startsWith(currentRoot),'source path escapes restored compiler root');
 assert.equal(sha(fs.readFileSync(local)),digest,name);
}
assert(!Object.keys(snapshot.classes).some(name=>name.startsWith('Host::Wire')));
const module=await WebAssembly.compile(fs.readFileSync(prefix+'.wasm'));
const imports=WebAssembly.Module.imports(module),exports=WebAssembly.Module.exports(module);
assert(imports.every(i=>i.module.startsWith('chiburu:host/')&&i.kind==='function'));
assert.deepEqual(exports.filter(e=>e.kind==='function').map(e=>e.name).sort(),['alloc_input','wit_call']);
const result={passed:true,scope:'release artifact consistency; semantic authority is the bound release proof',
 wasm_sha256:sha(fs.readFileSync(prefix+'.wasm')),wat_sha256:proof.emitted_wat_sha256,
 source_root_relocated:path.resolve(recordedRoot)!==path.resolve(currentRoot),source_files_checked:Object.keys(proof.source_sha256).length,fresh_emitter:proof.fresh_emitter,imports,exports,
 captured_ireps:snapshot.ireps.length,removed_ireps:proof.removed_irep_bodies.length,
 retained_ireps:proof.retained_irep_bodies.length,selector_transfer:proof.selector_transfer};
fs.writeFileSync(prefix+'.artifact-verification.json',JSON.stringify(result,null,2)+'\n');
console.log(JSON.stringify({...result,exports:undefined,selector_transfer:undefined}));
