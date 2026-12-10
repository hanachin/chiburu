import assert from 'node:assert/strict';
import {encode,decode} from '../codec.mjs';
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
console.log(JSON.stringify({passed:true,checks,scope:'offset views, Buffer input, independent returned bytes, malformed frames'}));
