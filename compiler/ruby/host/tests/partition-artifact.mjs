import fs from 'node:fs';
import assert from 'node:assert/strict';
const prefix=process.argv[2];
const manifest=JSON.parse(fs.readFileSync(prefix+'.manifest.json'));
const proof=manifest.body_release, partition=proof.ir_body_partition;
assert.equal(manifest.deletion_authority,true);
assert.equal(proof.applied,true);
assert.equal(partition.version,'assembly-body-partition-v1');
assert.equal(partition.deletion_authority,false); // Semantic authority is still Release.
assert.deepEqual(partition.logical_retained,proof.retained_irep_bodies);
assert.deepEqual(partition.logical_removed,proof.removed_irep_bodies);
assert.equal(partition.generator_invocations,0);
assert.equal(partition.heap_allocation_performed,false);
assert.equal(partition.all_other_fields_identical,true);
assert.equal(proof.fresh_emitter,undefined);
assert.equal(manifest.timings.fresh_emitter,undefined);
assert.equal(manifest.timings.selected_emission,undefined);
assert(Number.isFinite(manifest.timings.ir_body_partition));
const actual=manifest.function_names.filter(n=>/^vm_aot_\d+$/.test(n)).sort();
assert.deepEqual(actual,partition.physical_retained);
console.log(JSON.stringify({passed:true,logical_retained:partition.logical_retained.length,
 logical_removed:partition.logical_removed.length,physical_retained:actual.length,
 scope:'IR partition artifact consistency; independent semantic authority remains the bound Release proof'}));
