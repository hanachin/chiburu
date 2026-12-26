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

function refused(mode, expected, source, out) {
  const result = spawnSync(compiler, [mode, source, baseline, out], {encoding: 'utf8'});
  if (result.error) throw result.error;
  assert.equal(result.status, 2, result.stdout + result.stderr);
  assert.ok(result.stderr.includes(expected), result.stderr);
  assert.ok(!fs.existsSync(out));
  console.log(expected);
}

checkMutations(process.argv[2], {
  'selected intrinsic overridden': s => override(s, 'String#+'),
  'selected intrinsic overridden: String#__to_str': s => override(s, 'String#__to_str'),
  'visibility': s => { (s.method_visibility ??= {})['String#+'] = 'private'; },
  'undefined_methods: Array#shift': s => { (s.classes.Array.undefined_methods ??= []).push('shift'); },
}, refused.bind(null, '--returning'));

// A request-selected String call keeps the complete core contract. The
// automatic fallback must check the same admitted image after static refusal.
function changeBody(snapshot, name) {
  const id = snapshot.core_methods[name];
  const record = snapshot.ireps.find(row => row.id === id);
  record.instructions[0].op = 'NOP';
}

checkMutations(process.argv[3], {
  'returning core addition changed: SingletonClass:File#join': s => changeBody(s, 'SingletonClass:File#join'),
  'returning core addition changed: SingletonClass:Hash#__pattern_values': s => changeBody(s, 'SingletonClass:Hash#__pattern_values'),
  'returning core addition rebound': s => { s.method_visibility['SingletonClass:File#__join_paths'] = 'private'; },
  'returning core method set changed': s => { delete s.core_methods['SingletonClass:File#__join_path_end']; },
  'returning singleton ancestry changed': s => { s.classes['SingletonClass:Hash'].super = s.classes.Object.id; },
}, refused.bind(null, '--auto'));
