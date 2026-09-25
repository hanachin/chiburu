import {test} from 'node:test';
import assert from 'node:assert/strict';
import {openServices} from '../services.mjs';
import * as d1 from '../host/d1/sql.mjs';

function fixture(result){
 const calls=[];
 const DB={prepare(sql){calls.push(['prepare',sql]);return {bind(...params){calls.push(['bind',params]);return {async run(){calls.push(['run']);return result;}};}};}};
 const call=(operation,input)=>openServices({env:{DB},backends:{'d1://sql':d1}}).forRequest(new Request('https://example.test')).call(operation,'d1://sql',input);
 return {call,calls};
}

test('D1 read returns results and defaults params to an empty Array',async()=>{
 const {call,calls}=fixture({success:true,results:[{id:1,title:'Hello',body:null}],meta:{}});
 assert.deepEqual(await call('read',{sql:new TextEncoder().encode('SELECT * FROM articles')}),[{id:1,title:'Hello',body:null}]);
 assert.deepEqual(calls,[['prepare','SELECT * FROM articles'],['bind',[]],['run']]);
});

test('D1 write and delete expose only their public result fields',async()=>{
 const result={success:true,results:[],meta:{changes:1,last_row_id:42,duration:3}};
 const write=fixture(result),remove=fixture(result);
 assert.deepEqual(await write.call('write',{sql:'INSERT INTO articles VALUES (?)',params:['Hello']}),{changes:1,last_row_id:42});
 assert.deepEqual(await remove.call('delete',{sql:'DELETE FROM articles WHERE id = ?',params:[42]}),{changes:1});
});

test('D1 rejects unsupported params, BLOB results, failures and missing bindings',async()=>{
 await assert.rejects(()=>fixture({success:true,results:[],meta:{}}).call('read',{sql:'SELECT ?',params:[{}]}),/unsupported D1 param/);
 await assert.rejects(()=>fixture({success:true,results:[{blob:[1,2]}],meta:{}}).call('read',{sql:'SELECT blob'}),/unsupported value/);
 await assert.rejects(()=>fixture({success:false,results:[],meta:{}}).call('read',{sql:'SELECT 1'}),/D1 query failed/);
 const call=openServices({env:{},backends:{'d1://sql':d1}}).forRequest(new Request('https://example.test')).call;
 await assert.rejects(()=>call('read','d1://sql',{sql:'SELECT 1'}),/not configured/);
});
