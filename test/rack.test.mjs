import {MAX_RESPONSE_BYTES} from '../rack.mjs';
import {test} from 'node:test';
import assert from 'node:assert/strict';
import {rackEnvironment,rackResponse} from '../rack.mjs';

test('rack env uses Web Request and reserved CGI content headers',()=>{
 const request=new Request('https://example.test:8443/path?q=1',{headers:{'content-length':'0','content-type':'text/plain','x-foo':'bar'}});
 Object.defineProperty(request,'cf',{value:{httpProtocol:'HTTP/2'}});
 const env=rackEnvironment(request);
 assert.equal(env.PATH_INFO,'/path');assert.equal(env.QUERY_STRING,'q=1');assert.equal(env.SERVER_NAME,'example.test');assert.equal(env.SERVER_PORT,'8443');assert.equal(env.SERVER_PROTOCOL,'HTTP/2');assert.equal(env['rack.url_scheme'],'https');
 assert.equal(env.CONTENT_LENGTH,'0');assert.equal(env.HTTP_X_FOO,'bar');assert(!('HTTP_CONTENT_LENGTH' in env));
});

test('reject invalid headers and content length',()=>{
 for(const headers of [{'X-Test':'x'},{x:'a\r\nb'},{x:42},{status:'200'},{'rack.hijack':'x'},{'content-length':'bad'}])assert.throws(()=>rackResponse(200,headers,'GET'));
 assert.throws(()=>rackResponse(204,{'content-type':'text/plain'},'GET'));
 const response=rackResponse(200,{'content-length':'2'},'GET');response.push('x');assert.throws(()=>response.finish());
});

test('response is bounded and validates chunk types',()=>{const response=rackResponse(200,{},'GET');assert.throws(()=>response.push(1));assert.throws(()=>response.push(new Uint8Array(MAX_RESPONSE_BYTES+1)));});
