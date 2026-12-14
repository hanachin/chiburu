import assert from 'node:assert/strict';
import {execFileSync, spawnSync} from 'node:child_process';
import {existsSync, mkdtempSync, mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join, resolve} from 'node:path';
import {fileURLToPath} from 'node:url';
import {gunzipSync} from 'node:zlib';
import {checkMutations} from './prepared_mutations.mjs';

const [binary, kind, tracePath] = process.argv.slice(2);
if (!binary || (kind && (!['application','effects'].includes(kind) || !tracePath)))
  throw Error('Usage: check_diagnostics.mjs COMPILER [application|effects TRACE.json]');
const compiler = resolve(binary);
const validation = fileURLToPath(new URL('./', import.meta.url));
const source = join(validation, '../compiler/ruby');
const baseline = join(source, 'build/native-core-baseline.json');
const fixtures = join(validation, 'fixtures/compiler');
const work = mkdtempSync(join(tmpdir(), 'chiburu-diagnostics-'));
const trace = [];
try {
  const requests = join(work, 'requests.json');
  if (kind !== 'effects')
    writeFileSync(requests, gunzipSync(readFileSync(join(validation, 'fixtures/diagnostic-requests.json.gz'))));
  for (const name of ['363','364','365','clock']) {
    const clock = name === 'clock';
    if (kind && (kind === 'effects') !== clock) continue;
    const snapshot = join(fixtures, clock ? 'clock-twice.json' : 'app-'+name+'.json');
    const dest = join(work, name);
    mkdirSync(dest);
    execFileSync(compiler, [snapshot, baseline, dest], {stdio:['ignore','ignore','inherit']});
    assert.deepEqual(readdirSync(dest).sort(), ['application.wasm', 'manifest.json']);
    const manifest = JSON.parse(readFileSync(join(dest, 'manifest.json'), 'utf8'));
    assert.equal(manifest.emission_optimization.backend, 'wast-ast');
    assert.ok(manifest.emission_optimization.recorded_functions > 0);
    const wasm = join(dest, 'application.wasm');
    const vectors = clock ? join(validation, 'clock_requests.json') : requests;
    const args = {maxBuffer:16 * 1024 * 1024};
    const expected = JSON.parse(execFileSync(process.env.RUBY || 'ruby', [join(validation, 'diagnostic_oracle.rb'), name, vectors], args));
    const actual = JSON.parse(execFileSync(process.execPath, [join(validation, clock ? 'execute_host.mjs' : 'execute_wasm.mjs'), wasm, vectors], args));
    const imports = WebAssembly.Module.imports(new WebAssembly.Module(readFileSync(wasm)));
    if (!clock) assert.equal(imports.length, 0);
    assert.equal(actual.length, expected.length);
    for (const [i, row] of actual.entries()) {
      const ref = expected[i], label = name + ' ' + ref.id;
      assert.deepEqual([row.id,row.status,row.hex], [ref.id,ref.status,ref.hex], label);
      assert.deepEqual([row.second_status,row.second_length], [1,0], label);
      if (clock) {
        assert.deepEqual(row.calls, ref.calls, label);
        assert.deepEqual([row.first_call_count,row.second_call_count], [ref.calls.length,ref.calls.length], label);
      }
      if (tracePath) trace.push({actual:row, expected:ref, imports:imports.length});
    }
    console.log(name, actual.length);
  }
  if (tracePath) writeFileSync(tracePath, JSON.stringify(trace));
  else checkMutations(join(fixtures,'app-365.json'), {
    root(snapshot) {
      const wrapper = snapshot.objects.find(object => object.id === snapshot.root_app_id);
      assert.ok(wrapper);
      wrapper.class = 'Object';
    },
  }, (_name, invalid, dest) => {
    mkdirSync(dest);
    const result = spawnSync(compiler, [invalid, baseline, dest], {encoding:'utf8'});
    assert.equal(result.status, 2);
    assert.match(result.stderr, /root application wrapper changed/);
    assert.ok(!existsSync(join(dest,'application.wasm')));
    console.log('invalid entry rejected');
  });
} finally { rmSync(work, {recursive:true, force:true}); }
