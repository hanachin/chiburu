import assert from 'node:assert/strict';
import {encode,decode} from '../codec.mjs';
import {createAccessService} from '../../../../runtime/host/cloudflare/access.mjs';
import {encodeTree} from '../../../../runtime/host/json/value-tree.mjs';
import {textStorage} from '../text-storage.mjs';
let checks=0;
const cases=[
 [{kind:'u8'},255],[{kind:'u32'},4294967295],[{kind:'s32'},-2147483648],
 [{kind:'s64'},-(1n<<60n)],[{kind:'s64'},(1n<<60n)-1n],
 [{kind:'f64'},Math.PI],[{kind:'bool'},true],[{kind:'string'},'沖縄🌺'],
 [{kind:'option',args:[{kind:'u32'}]},null],
 [{kind:'list',args:[{kind:'s32'}]},[-1,0,2147483647]],
 [{kind:'record',fields:{x:{kind:'u32'},s:{kind:'string'}}},{x:123456,s:'offset'}],
 [{kind:'list',args:[{kind:'u8'}]},Uint8Array.of(0,255,1)]
];
for(const [type,value] of cases){
 const wire=encode(type,value);
 for(const make of [n=>new Uint8Array(n),n=>Buffer.alloc(n)]){
  const backing=make(wire.length+17);backing.fill(231);backing.set(wire,7);
  const input=backing.subarray(7,7+wire.length);
  const decoded=decode(type,input);assert.deepEqual(decoded,value);checks++;
  backing.fill(0);assert.deepEqual(decoded,value);checks++;
 }
}
for(const wire of [Uint8Array.of(1),Uint8Array.of(0,0,0,0,1)]){
 assert.throws(()=>decode({kind:'u32'},wire),/bounds|trailing/);checks++;
}
assert.throws(()=>decode({kind:'bool'},Uint8Array.of(2)),/bool/);checks++;
assert.throws(()=>decode({kind:'string'},Uint8Array.of(1,0,0,0,255)),/encoded data/);checks++;
assert.throws(()=>decode({kind:'list',args:[{kind:'u8'}]},Uint8Array.of(255,255,255,255)),/bounds/);checks++;

// Exercise growth on both a fixed-width value and a byte span. Words
// after a resize must be written through the new DataView.
const bytes = {kind:'list',args:[{kind:'u8'}]};
const large = {kind:'tuple',args:[bytes,{kind:'s64'},bytes,{kind:'string'}]};
const values = [new Uint8Array(120).fill(0x7f), -9n, new Uint8Array(1024).fill(0xff), 'a🍓'];
const wire = encode(large, values);
assert.deepEqual(decode(large, wire), values); checks++;
assert.equal(encode(bytes, new Uint8Array(1048572)).length, 1048576); checks++;
assert.throws(()=>encode(bytes, new Uint8Array(1048573)), /frame limit/); checks++;

const storage = textStorage(()=>{throw Error('unexpected materialization');});
const string = {kind:'string'};
// GC host replies may mix inline UTF-8 and references. Positions are
// measured in bytes, while the short-string test observes JS code units.
{
  const positions = [];
  const fields = {
    keep(text) { return {text,bytes:Buffer.byteLength(text)}; },
    lookup(entry) { return entry; },
    place(offset,entry) { positions.push(offset);return entry.bytes; },
  };
  const short = '🍓'.repeat(8);
  const long = short + 'a';
  const frame = encode({kind:'tuple',args:[string,string]},[short,long],fields);
  const prefix = encode(string,short);
  assert.deepEqual(frame.subarray(0,prefix.length),prefix);
  assert.deepEqual(positions,[prefix.length]);
  assert.equal(frame.length,prefix.length+4);
  assert.equal(new DataView(frame.buffer).getUint32(prefix.length,true),0x80000000+Buffer.byteLength(long));
  assert.throws(()=>encode(string,'\ud800',fields),/WIT string/);
  assert.throws(()=>encode(string,'x'.repeat(1048573),fields),/frame limit/);
  checks+=6;
}

for (const prefix of ['', 'x'.repeat(511)]) {
  for (const tail of ['', '\x7f', '\u0080', '\u07ff', '\u0800', '\ud7ff', '\ue000', '\uffff', '\ud800\udc00', '\udbff\udfff', 'a🍓b\0猫']) {
    const text = prefix + tail;
    const id = storage.keep(text);
    assert.equal(storage.imports.size(id), Buffer.byteLength(text));
    assert.equal(storage.imports.characters(id), [...text].length);
    checks++;
  }
  for (const tail of ['\ud800', '\ud800a', '\ud800\ud800', '\udfff', '🍓\udc00']) {
    const text = prefix + tail;
    assert.throws(()=>encode(string, text, storage), /WIT string/);
    // Rack byte fields accept the TextEncoder replacement bytes.
    assert.deepEqual(encode(bytes, text, undefined, storage), encode(bytes, new TextEncoder().encode(text)));
    checks++;
  }
}
// Public callers decline the offer. The private response still charges
// its canonical size, including text that never entered linear memory.
const reply = textStorage(()=>{throw Error('unexpected materialization');});
const offer = reply.imports['response-body'];
const title = reply.keep('🍓');
assert.equal(offer(title,0),0);
reply.enableResponse();
assert.equal(offer(title,0),1);
assert.equal(reply.responseBody(new Uint8Array(),0,1048572),'🍓');
assert.throws(()=>reply.responseBody(new Uint8Array(),0,1048573),/bounds/);
assert.throws(()=>offer(title,0),/bounds/);
const mixed = textStorage(()=>{throw Error('unexpected materialization');});
mixed.enableResponse();
const value = mixed.keep('猫');
mixed.imports['response-body'](value,17);
mixed.imports['response-body'](value,17);
const result = mixed.responseBody(Uint8Array.of(255,0),18,14);
assert.deepEqual(Buffer.from(await result.arrayBuffer()), Buffer.concat([Buffer.of(255),Buffer.from('猫猫'),Buffer.of(0)]));
assert.throws(()=>mixed.responseBody(new Uint8Array(),18,14),/bounds/);
checks+=7;

// Only annotated bytes can cross bindings. Equal offsets in dynamic
// memory and different widths must never accidentally hit the cache.
const literals = new Map();
const memory = new WebAssembly.Memory({initial:1});
new Uint8Array(memory.buffer).set([97,98],8);
const first = textStorage(()=>memory,0,literals);
assert.equal(first.imports['decode-ref'](-8,2),'ab');
assert.equal(literals.size,1);
const next = textStorage(()=>memory,0,literals);
assert.equal(next.imports['decode-ref'](-8,2),'ab');
assert.equal(next.imports['decode-ref'](-8,1),'a');
new Uint8Array(memory.buffer)[8]=99;
assert.equal(next.imports['decode-ref'](8,2),'cb');
assert.equal(next.imports['decode-ref'](-8,2),'ab');
assert.equal(literals.size,2);
const bounded = new Map();
const table = textStorage(()=>memory,0,bounded);
for(let i=1;i<=300;i++)table.imports.decode(-i,1);
assert.equal(bounded.size,256);
assert.equal(next.imports.decode(-8,256)!==0,true);
assert.equal(literals.size,2);
checks+=9;

// A direct HTTP result must not allocate an entry in the wire ID space.
{
  const binding = textStorage(()=>memory);
  const refs = binding.imports;
  assert.equal(refs['response-ref']('🍓',4),0);
  binding.enableResponse();
  assert.equal(refs['response-ref']('🍓',4),1);
  assert.equal(binding.responseBody(new Uint8Array(),0,0),'🍓');
  const id = refs['spill-ref']('猫',-1);
  assert.equal(id,1);
  assert.equal(refs['borrow-ref'](id),'猫');
  assert.equal(refs.size(id),3);
  assert.throws(()=>refs['borrow-ref'](id | 0x40000000),/invalid guest text reference/);
  assert.throws(()=>first.imports['borrow-ref'](id),/invalid guest text reference/);
  checks+=8;
}

const identity = {email:'editor@example.org', nested:['🍓']};
const get = createAccessService(identity)['get-identity'];
assert.deepEqual(get().ok,encodeTree(identity));
assert.deepEqual(get.withTextStorage(textStorage(()=>memory)).ok,encodeTree(identity,textStorage(()=>memory)));
assert.throws(()=>createAccessService({email:'\ud800'})['get-identity'].withTextStorage(storage),/WIT string/);
assert.deepEqual(createAccessService(null)['get-identity'].withTextStorage(storage).ok,Uint8Array.of(0));
checks+=4;
console.log(JSON.stringify({passed:true,checks,scope:'wire frames, byte ownership, text references and bounds'}));
