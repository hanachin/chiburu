import assert from 'node:assert/strict';
import {textStorage} from '../compiler/ruby/host/text-storage.mjs';
import {readFileSync} from 'node:fs';
import {stringOptions} from './compile_options.mjs';

function word(value) {
  const bytes = Buffer.alloc(4);
  bytes.writeUInt32LE(value);
  return bytes;
}

const bytes = value => Buffer.isBuffer(value) ? value : Buffer.from(value);
function field(value) {
  const data = bytes(value);
  return Buffer.concat([word(data.length), data]);
}

function request(fields, body = '') {
  return Buffer.concat([word(fields.length), ...fields.flatMap(pair => pair.map(field)), field(body)]);
}

const complete = request([['REQUEST_METHOD', 'GET'], ['PATH_INFO', '/health']], 'data');
const cases = Array.from({length: complete.length}, (_, end) => [`truncated-${end}`, complete.subarray(0, end)]);
cases.push(
  ['field limit', word(4097)],
  ['overlong name', Buffer.concat([word(1), word(0xffffffff)])],
  ['overlong value', Buffer.concat([word(1), field('NAME'), word(0xffffffff)])],
  ['overlong body', Buffer.concat([word(0), word(0xffffffff)])],
  ['duplicate name', request([['PATH_INFO', '/health'], ['PATH_INFO', '/items']])],
  ['invalid name encoding', request([[Buffer.of(0xff), 'value']])],
  ['reserved name', request([['rack.input', 'value']])],
  ['trailing bytes', Buffer.concat([complete, Buffer.of(1)])],
);

const modules = process.argv.slice(2);
assert.ok(modules.length > 0, 'pass one or more compiled Wasm files');
for (const filename of modules) {
  const module = new WebAssembly.Module(readFileSync(filename), stringOptions);
  for (const [name, input] of cases) {
    const imports = Object.create(null);
    for (const entry of WebAssembly.Module.imports(module)) {
      assert.equal(entry.kind, 'function');
      if (entry.module === 'chiburu:frame/v1') {
        imports[entry.module] ??= Object.create(null);
        imports[entry.module][entry.name] = Function.prototype.call.bind(DataView.prototype[entry.name]);
        continue;
      }
      if(entry.module==='chiburu:text/v2'){
        imports[entry.module] ??= textStorage(()=>exports.memory).imports;
        continue;
      }
      imports[entry.module] ??= Object.create(null);
      imports[entry.module][entry.name] = () => assert.fail(`Host call during ${name}`);
    }
    const {exports} = new WebAssembly.Instance(module, imports);
    if (exports.new_ruby_state) {
      const state = exports.new_ruby_state();
      const at = exports.alloc_input(input.length, state);
      exports.write_frame(new DataView(input.buffer, input.byteOffset, input.length), at, input.length, state);
      assert.deepEqual(exports.wit_call(at, input.length, state, {}), [1, 0, 0], name);
      continue;
    }
    const at = exports.alloc_input(input.length);
    new Uint8Array(exports.memory.buffer, at, input.length).set(input);
    assert.deepEqual(exports.wit_call(at, input.length), [1, 0, 0], name);
  }
}
console.log(JSON.stringify({passed: true, cases: cases.length, host_calls: 0}));
