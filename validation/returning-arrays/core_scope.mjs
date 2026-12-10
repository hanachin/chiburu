// Check that the native compiler refuses overrides of the selected intrinsics.
import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import fs from 'node:fs';
import {fileURLToPath} from 'node:url';
import {checkMutations} from '../prepared_mutations.mjs';

const compiler = process.env.CHIBURU_ANALYSIS ?? fileURLToPath(new URL('../../target/debug/chiburu-analysis', import.meta.url));
const baseline = fileURLToPath(new URL('../../compiler/ruby/build/native-core-baseline.json', import.meta.url));

function override(snapshot, name) {
  assert.ok(Object.hasOwn(snapshot.methods, 'String#count'));
  snapshot.methods[name] = snapshot.methods['String#count'];
  delete snapshot.core_methods[name];
}

checkMutations(process.argv[2], {
  'selected intrinsic overridden': s => override(s, 'String#+'),
  'selected intrinsic overridden: String#__to_str': s => override(s, 'String#__to_str'),
  'visibility': s => { (s.method_visibility ??= {})['String#+'] = 'private'; },
  'undefined_methods: Array#shift': s => { (s.classes.Array.undefined_methods ??= []).push('shift'); },
}, (expected, source, out) => {
  const result = spawnSync(compiler, ['--returning', source, baseline, out], {encoding: 'utf8'});
  if (result.error) throw result.error;
  assert.equal(result.status, 2, result.stdout + result.stderr);
  assert.ok(result.stderr.includes(expected), result.stderr);
  assert.ok(!fs.existsSync(out));
  console.log(expected);
});
