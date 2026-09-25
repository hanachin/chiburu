import {test} from 'node:test';
import assert from 'node:assert/strict';
import {routeHost} from '../routes-host.mjs';
import {openServices} from '../services.mjs';
const routeMatch=routeHost({version:1,routes:[
 {method:'GET',pattern:'/users/new'},
 {method:'GET',pattern:'/users/:id'},
 {method:'POST',pattern:'/users/:id'},
 {method:'DELETE',pattern:'/users/:id'},
 {method:'GET',pattern:'/files/*'}
]});
const env=(path,method='GET')=>openServices({routeMatch}).forRequest(new Request('https://example.test'+path,{method})).call('read','rack://env');
test('method, declaration order, captures and Unicode',()=>{
 assert.equal(env('/users/new')['chiburu.route_pattern'],'/users/new');
 assert.equal(env('/users/42?q=x','POST')['chiburu.route_params'].id,'42');
 assert.equal(env('/users/42','DELETE')['chiburu.route_pattern'],'/users/:id');
 assert.equal(env('/users/%E7%8C%AB')['chiburu.route_params'].id,'猫');
 assert.equal(env('/files/a%2Fb/c')['chiburu.route_params']['0'],'a/b/c');
});
test('misses omit both route keys and do not leak previous matches',()=>{
 for(const [path,method] of [['/none','GET'],['/users/1','HEAD'],['/users/1','PUT']]){
  const value=env(path,method);
  assert.equal(Object.hasOwn(value,'chiburu.route_pattern'),false);
  assert.equal(Object.hasOwn(value,'chiburu.route_params'),false);
 }
 assert.equal(env('/users/2')['chiburu.route_params'].id,'2');
});
test('bad patterns and malformed URL encoding fail',()=>{
 assert.throws(()=>routeHost({version:1,routes:[{method:'GET',pattern:'/('}]}));
 assert.throws(()=>env('/users/%ZZ'),{status:400});
});
