import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {join, resolve} from 'node:path';
import {pathToFileURL} from 'node:url';
import {instrument} from '../instrument_wasm.mjs';
import {observeInstances} from '../observe_instances.mjs';

const release = resolve(process.argv[2]);
const {instantiate} = await import(pathToFileURL(join(release, 'app.mjs')));
const bytes = readFileSync(join(release, 'app.wasm'));
const api = await instantiate(instrument(bytes).wasm);
let counters;
const stop = observeInstances({instance(value) { counters = value.exports; }});
const extra = Object.fromEntries(Array.from({length:16}, (_,i)=>['HTTP_X_SLOT_'+i, String(i)]));
try {
  for (const text of ['沖縄🍓', 'x\0y', 'e\u0301', '']) {
    const fields = {...extra, PATH_INFO:'/', QUERY_STRING:text};
    const body = '<ul>' + ('<li>' + text + ':' + text + '</li>').repeat(16) + '</ul>';
    const reply = await api.fetch(new Request('https://example.org/'), {fields});
    assert.equal(await reply.text(), body);
    assert.equal(reply.headers.get('content-length'), String(Buffer.byteLength(body)));
    assert.equal(counters.__chiburu_count_string_borrows.value, 1n, 'one read for a repeated request input');
    assert.equal(counters.__chiburu_count_string_results.value, 0n, 'no intermediate IDs');
    assert.equal(counters.__chiburu_count_string_offers.value, 1n, 'return the final reference directly');
    assert.ok(counters.__chiburu_count_builtin_concat.value <= 81n, 'bytesize does not repeat the joins');
    const canonical = await api.call(fields);
    assert.deepEqual(Buffer.from(canonical.body), Buffer.from(body));
  }
  const binary = Buffer.from([0x61, 0xff, 0x80]);
  const raw = await api.call({...extra, PATH_INFO:'/', QUERY_STRING:binary});
  const item = Buffer.concat([Buffer.from('<li>'), binary, Buffer.from(':'), binary, Buffer.from('</li>')]);
  assert.deepEqual(Buffer.from(raw.body), Buffer.concat([Buffer.from('<ul>'), ...Array(16).fill(item), Buffer.from('</ul>')]));
  assert.equal(counters.__chiburu_count_string_offers.value, 0n);
  await assert.rejects(api.fetch(new Request('https://example.org/'), {
    fields:{...extra, PATH_INFO:'/', QUERY_STRING:'x'.repeat(32768)},
  }), /Guest exception/);
} finally {
  stop();
}
console.log('Native reference arguments, response transfer, byte fallback and frame limit passed');
