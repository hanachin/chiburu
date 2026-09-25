import {test} from 'node:test';
import assert from 'node:assert/strict';
import {openServices} from '../services.mjs';
const encoder=new TextEncoder();
const call=(...args)=>openServices().forRequest(new Request('https://example.test')).call(...args);
test('JSON resources read nested Unicode, scalar and null values',()=>{
 for(const value of [null,true,false,123,1.25,'沖縄',[1,null,{'名前':'Ruby'}]]){
  const source=JSON.stringify(value);
  assert.deepEqual(call('read','json://value',encoder.encode(source)),value);
  assert.equal(call('read','json://text',value),source);
 }
});
test('JSON text decodes Ruby strings recursively and preserves dangerous keys as data',()=>{
 const value=Object.assign(Object.create(null),JSON.parse('{"__proto__":"data"}'),{nested:[encoder.encode('沖縄')]});
 assert.equal(call('read','json://text',value),'{"__proto__":"data","nested":["沖縄"]}');
 assert.equal(Object.getPrototypeOf(call('read','json://value','{"__proto__":42}')),Object.prototype);
});
test('JSON invalid input, UTF-8, cycles, non-finite numbers and writes fail',()=>{
 const cycle=[];cycle.push(cycle);
 for(const value of [cycle,NaN,Infinity,undefined,1n,Uint8Array.of(255)])assert.throws(()=>call('read','json://text',value));
 for(const value of ['{','9007199254740993','1e400','"\\ud800"',123,Uint8Array.of(255)])assert.throws(()=>call('read','json://value',value));
 assert.throws(()=>call('read','json://value'));
 assert.throws(()=>call('read','json://text',1,2));
 assert.throws(()=>call('write','json://text',{}),/not writable/);
});
test('custom backends share only per-request context and receive env and ctx',()=>{
 const services=openServices({env:{prefix:'ok'},backends:{'test://state':{
  write(context,value){context.saved=value;return null;},read(context){return [context.env.prefix,context.saved??null];}
 }}});
 const a=services.forRequest(new Request('https://example.test')),b=services.forRequest(new Request('https://example.test'));
 a.call('write','test://state',1);
 assert.deepEqual(a.call('read','test://state'),['ok',1]);assert.deepEqual(b.call('read','test://state'),['ok',null]);
});
