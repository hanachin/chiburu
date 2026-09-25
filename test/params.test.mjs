import {MAX_BODY_BYTES} from '../params-host.mjs';
import {test} from 'node:test';
import assert from 'node:assert/strict';
import {bodyParams,formParams} from '../params-host.mjs';
import {routeHost} from '../routes-host.mjs';
import {openServices} from '../services.mjs';
const plain=value=>JSON.parse(JSON.stringify(value));
test('multipart text fields use form rules and merge precedence',async()=>{
 const data=new FormData();
 for(const [key,value] of [['name','猫 + % & ='],['tags[]','a'],['tags[]','b'],['user[name]','nested'],['empty',''],['same','first'],['same','last'],['id','body']])data.append(key,value);
 const request=new Request('https://example.test/users/path?name=query&id=query',{method:'POST',body:data});
 const body=await bodyParams(request);
 assert.deepEqual(plain(body),{name:'猫 + % & =',tags:['a','b'],user:{name:'nested'},empty:'',same:'last',id:'body'});
 const routeMatch=routeHost({version:1,routes:[{method:'POST',pattern:'/users/:id'}]});
 const env=openServices({routeMatch}).forRequest(request,body).call('read','rack://env');
 assert.equal(env['chiburu.params'].id,'path');
 assert.equal(env['chiburu.params'].name,'query');
});
test('empty, malformed and oversized multipart',async()=>{
 assert.deepEqual(plain(await bodyParams(new Request('https://example.test/',{method:'POST',body:new FormData()}))),{});
 await assert.rejects(bodyParams(new Request('https://example.test/',{method:'POST',headers:{'content-type':'multipart/form-data'},body:'broken'})),{status:400});
 const data=new FormData();data.append('text','x'.repeat(MAX_BODY_BYTES));
 const encoded=new Response(data);
 await assert.rejects(bodyParams(new Request('https://example.test/',{method:'POST',headers:encoded.headers,body:await encoded.arrayBuffer()})),{status:413});
});
test('nested forms, arrays, duplicate scalar and Unicode',()=>{
 assert.deepEqual(plain(formParams('user[name]=%E7%8C%AB&tags[]=a&tags[]=b&x=1&x=2')),{user:{name:'猫'},tags:['a','b'],x:'2'});
 for(const input of ['x=1&x[y]=2','x[]=1&x=2','x[][y]=1','__proto__[x]=1','x=%FF'])assert.throws(()=>formParams(input));
});
test('JSON and forms parse before VM, params precedence and misses',async()=>{
 const request=new Request('https://example.test/users/path?id=query&name=query',{method:'POST',headers:{'content-type':'application/json'},body:'{"id":"body","name":"body","age":3}'});
 const routeMatch=routeHost({version:1,routes:[{method:'POST',pattern:'/users/:id'}]});
 const context=openServices({routeMatch}).forRequest(request,await bodyParams(request));
 const env=context.call('read','rack://env');
 assert.deepEqual(plain(env['chiburu.params']),{id:'path',name:'query',age:3});
 assert.equal(context.call('read','rack://env'),env);
 assert.deepEqual(plain(openServices().forRequest(new Request('https://example.test/')).call('read','rack://env')['chiburu.params']),{});
 const form=new Request('https://example.test/',{method:'POST',headers:{'content-type':'application/x-www-form-urlencoded'},body:'x[]=1&x[]=2'});
 assert.deepEqual(plain(await bodyParams(form)),{x:['1','2']});
});
test('bad JSON, size bound and non-object JSON',async()=>{
 const req=body=>new Request('https://example.test/',{method:'POST',headers:{'content-type':'application/json'},body});
 await assert.rejects(bodyParams(req('{')),{status:400});
 await assert.rejects(bodyParams(req(' '.repeat(MAX_BODY_BYTES+1))),{status:413});
 assert.deepEqual(await bodyParams(req('[1,true]')),{_json:[1,true]});
});
