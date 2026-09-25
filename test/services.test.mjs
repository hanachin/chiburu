import {test} from 'node:test';
import assert from 'node:assert/strict';
import {openServices} from '../services.mjs';

const request=()=>new Request('https://example.test/');

test('whole response resource accepts [status, headers, body]',async()=>{
 const context=openServices().forRequest(request());
 context.call('write','rack://response',[200,{'content-type':'text/plain'},['a','b']]);
 const response=context.result();
 assert.equal(response.status,200);assert.equal(response.headers.get('content-type'),'text/plain');assert.equal(await response.text(),'ab');
});

test('split response resources append body writes in order',async()=>{
 const context=openServices().forRequest(request());
 context.call('write','rack://response/status',200);
 context.call('write','rack://response/headers',{});
 context.call('write','rack://response/body','a');
 context.call('write','rack://response/body','b');
 assert.equal(await context.result().text(),'ab');
});

test('Regexp resources separate boolean and match data',()=>{
 const calls=[];
 const regexpMatch=(...args)=>{calls.push(['data',...args]);return [[1,2]];};
 regexpMatch.test=(...args)=>{calls.push(['test',...args]);return true;};
 const context=openServices({regexpMatch}).forRequest(request());
 assert.equal(context.call('read','regexp://match',[0,'a',0]),true);
 assert.deepEqual(context.call('read','regexp://match/data',[0,'a',0]),[[1,2]]);
 assert.deepEqual(calls,[['test',0,'a',0],['data',0,'a',0]]);
});
