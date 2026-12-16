// Instrument the stripped Wasm32 modules produced by Chiburu. Counters are
// appended to the global section, so existing global indices stay valid.
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFileSync, writeFileSync} from 'node:fs';
import {pathToFileURL} from 'node:url';

const commonCounters = ['instructions', 'internal_calls', 'host_calls', 'indirect_calls',
  'branches', 'i32_constants', 'drops', 'local_reads', 'local_writes',
  'global_reads', 'global_writes', 'loads', 'stores', 'copy_bytes', 'init_bytes',
  'fill_bytes', 'grow_pages_requested'];
const prefix = '__chiburu_count_';

class Reader {
  constructor(bytes) { this.bytes = bytes; this.pos = 0; }
  take(n) {
    if (n > this.bytes.length - this.pos) throw Error('Truncated Wasm');
    this.pos += n;
    return this.bytes.subarray(this.pos - n, this.pos);
  }
  byte() { return this.take(1)[0]; }
  u32() {
    let value = 0;
    for (let shift = 0; shift <= 28; shift += 7) {
      const byte = this.byte();
      value += (byte & 127) * 2 ** shift;
      if (byte < 128 && value <= 0xffffffff) return value;
    }
    throw Error('Invalid Wasm u32');
  }
  skipSigned() {
    // The input module has already been validated. Preserve full i64 immediates.
    while (this.byte() >= 128) {}
  }
  vector() { return this.take(this.u32()); }
  end() { assert.equal(this.pos, this.bytes.length, 'Unexpected trailing bytes'); }
}

function uleb(n) {
  const bytes = [];
  while (n >= 128) {
    bytes.push(128 + n % 128);
    n = Math.floor(n / 128);
  }
  return Buffer.from([...bytes, n]);
}

const vector = bytes => Buffer.concat([uleb(bytes.length), bytes]);
const section = (id, bytes) => Buffer.concat([Buffer.from([id]), vector(bytes)]);
const indexed = (op, index) => Buffer.concat([Buffer.from([op]), uleb(index)]);

function appendEntries(payload, entries) {
  const r = new Reader(payload);
  return Buffer.concat([uleb(r.u32() + entries.length), payload.subarray(r.pos), ...entries]);
}

function tableOfSections(raw) {
  const sections = new Map();
  const r = new Reader(raw);
  assert.deepEqual(r.take(8), Buffer.from([0, 97, 115, 109, 1, 0, 0, 0]));
  while (r.pos < raw.length) {
    const id = r.byte();
    if (id === 0 || sections.has(id)) throw Error('Expected a stripped module with unique sections');
    sections.set(id, r.vector());
  }
  return sections;
}

function dataInfo(payload) {
  const r = new Reader(payload);
  const info = {active_segments: 0, active_bytes: 0, passive_segments: 0, passive_bytes: 0};
  const count = r.u32();
  for (let i = 0; i < count; i++) {
    const flags = r.u32();
    if (flags === 1) {
      info.passive_segments++;
      info.passive_bytes += r.vector().length;
      continue;
    }
    if (flags === 2) assert.equal(r.u32(), 0);
    else assert.equal(flags, 0);
    assert.equal(r.byte(), 0x41);
    r.skipSigned();
    assert.equal(r.byte(), 0x0b);
    info.active_segments++;
    info.active_bytes += r.vector().length;
  }
  r.end();
  return info;
}

// Consume a supported instruction's immediates. Only direct calls and bulk
// operations need their first operand to select the appropriate counter.
function readImmediate(r, op) {
  if ([0x02, 0x03, 0x04, 0x41, 0x42].includes(op)) r.skipSigned();
  else if ([0x0c, 0x0d, 0x10, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x3f, 0x40, 0xd0, 0xd2].includes(op)) return r.u32();
  else if (op === 0x0e) {
    const length = r.u32();
    for (let i = 0; i <= length; i++) r.u32();
  } else if (op === 0x11 || (op >= 0x28 && op <= 0x3e)) {
    r.u32();
    r.u32();
  } else if (op === 0x43 || op === 0x44) r.take(op === 0x43 ? 4 : 8);
  else if (op === 0xfb) {
    // Request GC uses concrete struct and array types. The type section
    // stays intact. Read only the immediates used by the generated subset.
    const sub = r.u32();
    if (sub === 15) return sub; // array.len
    if (![0, 2, 5, 7, 11, 13, 14, 16, 17, 18].includes(sub)) throw Error('Unsupported GC opcode ' + sub);
    const type = r.u32();
    if ([2, 5, 17, 18].includes(sub)) r.u32();
    // Only the packed arena (type 0) measures lengths in bytes.
    return type === 0 ? sub : undefined;
  } else if (op === 0xfc) {
    const sub = r.u32();
    if (sub === 15) { r.u32(); return sub; }
    if (sub < 8 || sub > 11) throw Error('Unsupported bulk opcode ' + sub);
    r.u32();
    if (sub === 8 || sub === 10) r.u32();
    return sub;
  } else if (![0, 1, 5, 11, 15, 26, 27, 0xd1, 0xd4].includes(op) && !(op >= 0x45 && op <= 0xc4)) {
    throw Error('Unsupported Wasm opcode 0x' + op.toString(16));
  }
}

const extraCounter = new Map([[0x11, 'indirect_calls'], [0x41, 'i32_constants'], [0x1a, 'drops'],
  [0x04, 'branches'], [0x0c, 'branches'], [0x0d, 'branches'], [0x0e, 'branches'],
  [0x20, 'local_reads'], [0x21, 'local_writes'], [0x22, 'local_writes'],
  [0x23, 'global_reads'], [0x24, 'global_writes'], [0x40, 'grow_pages_requested']]);
const bulk = new Map([[8, 'init_bytes'], [10, 'copy_bytes'], [11, 'fill_bytes']]);

const arena = new Map([[13, 'loads'], [14, 'stores'], [16, 'fill_bytes'], [17, 'copy_bytes'], [18, 'init_bytes']]);

function instrumentCode(payload, increment, imports, constants, textCalls) {
  const r = new Reader(payload);
  const count = r.u32();
  const bodies = [uleb(count)];
  for (let i = 0; i < count; i++) {
    const original = r.vector();
    const body = new Reader(original);
    const groups = body.u32();
    for (let j = 0; j < groups; j++) {
      body.u32();
      const type = body.byte();
      if (type === 0x63 || type === 0x64) body.skipSigned();
      else assert.ok([0x7f, 0x7e, 0x7d, 0x7c, 0x6f].includes(type), 'Unsupported local type');
    }
    const code = [original.subarray(0, body.pos)];
    while (body.pos < original.length) {
      const start = body.pos;
      const op = body.byte();
      const arg = readImmediate(body, op);
      if (![2, 3, 5, 11].includes(op)) code.push(increment.instructions);
      let field = extraCounter.get(op);
      if (op === 0x10) field = imports[arg] ?? 'internal_calls';
      if (op >= 0x28 && op <= 0x3e) field = op < 0x36 ? 'loads' : 'stores';
      if (op === 0xfc) field = bulk.get(arg);
      if (op === 0xfb) field = arena.get(arg);
      if (field) code.push(increment[field]);
      if (op === 0x10 && textCalls[arg]) code.push(increment[textCalls[arg]]);
      if (op === 0x23 && arg < constants) code.push(increment.string_constants);
      if (op === 0xfc && arg === 15 && increment.string_results) code.push(increment.string_results);
      code.push(original.subarray(start, body.pos));
    }
    bodies.push(vector(Buffer.concat(code)));
  }
  r.end();
  return Buffer.concat(bodies);
}

// Only for sequential measurements on an instrumented copy. A production
// shared instance has no counter globals.
export function resetCounters(exports) {
  for (const [name, counter] of Object.entries(exports)) {
    if (name.startsWith(prefix)) counter.value = 0n;
  }
}

export function instrument(raw) {
  const module = new WebAssembly.Module(raw);
  const entries = WebAssembly.Module.imports(module);
  const imports = entries.filter(entry => entry.kind === 'function');
  const constants = entries.length - imports.length;
  assert.ok(entries.every(entry => entry.kind === 'function' ||
    (entry.kind === 'global' && entry.module === 'wasm:js/string-constants')), 'Unknown non-function import');
  assert.ok(!WebAssembly.Module.exports(module).some(entry => entry.name.startsWith(prefix)), 'Already instrumented');
  const sections = tableOfSections(raw);
  const metadata = {sha256: createHash('sha256').update(raw).digest('hex'), wasm_bytes: raw.length,
    original_imported_functions: imports.length, start: sections.has(8), ...dataInfo(sections.get(11))};
  // Builtins are imports in the file, but do not cross into JS when
  // compiled with builtins: ['js-string']. Count each operation separately.
  const calls = imports.map(i => i.module === 'wasm:js-string' ? 'builtin_' + i.name : 'host_calls');
  const textCounters = new Map([['borrow-ref', 'string_borrows'], ['spill-ref', 'string_results'],
    ['response-ref', 'string_offers']]);
  const textCalls = imports.map(i => i.module === 'chiburu:bridge/v1' && i.name === 'offer'
    ? 'string_offers' : i.module === 'chiburu:text/v2' && textCounters.get(i.name));
  const counters = [...new Set([...commonCounters, ...calls, ...textCalls.filter(Boolean)])];
  if (constants) counters.push('string_constants');
  if (calls.includes('builtin_concat') && !counters.includes('string_results')) counters.push('string_results');
  const originalGlobals = sections.get(6) ?? uleb(0);
  const first = constants + new Reader(originalGlobals).u32();
  const scratch = first + counters.length;
  const increment = {}, globals = [], exports = [];
  for (const [i, name] of counters.entries()) {
    const id = first + i;
    globals.push(Buffer.from([0x7e, 1, 0x42, 0, 0x0b]));
    exports.push(Buffer.concat([vector(Buffer.from(prefix + name)), indexed(3, id)]));
    // Bulk operations use their unsigned i32 length. Restore it to the stack
    // before executing the original instruction.
    increment[name] = name.endsWith('_bytes') || name === 'grow_pages_requested'
      ? Buffer.concat([indexed(0x24, scratch), indexed(0x23, id), indexed(0x23, scratch),
                       Buffer.from([0xad, 0x7c]), indexed(0x24, id), indexed(0x23, scratch)])
      : Buffer.concat([indexed(0x23, id), Buffer.from([0x42, 1, 0x7c]), indexed(0x24, id)]);
  }
  globals.push(Buffer.from([0x7f, 1, 0x41, 0, 0x0b]));
  const instrumentedGlobals = appendEntries(originalGlobals, globals);
  if (sections.has(6)) sections.set(6, instrumentedGlobals);
  sections.set(7, appendEntries(sections.get(7), exports));
  sections.set(10, instrumentCode(sections.get(10), increment, calls, constants, textCalls));
  const output = [raw.subarray(0, 8)];
  for (const [id, bytes] of sections) {
    if (id === 7 && !sections.has(6)) output.push(section(6, instrumentedGlobals));
    output.push(section(id, bytes));
  }
  const wasm = Buffer.concat(output);
  assert.ok(WebAssembly.validate(wasm), 'Invalid instrumented module');
  return {wasm, metadata};
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [input, output, report] = process.argv.slice(2);
  if (!report) throw Error('usage: instrument_wasm.mjs INPUT.wasm METERED.wasm METADATA.json');
  const {wasm, metadata} = instrument(readFileSync(input));
  writeFileSync(output, wasm);
  writeFileSync(report, JSON.stringify(metadata, null, 2) + '\n');
}
