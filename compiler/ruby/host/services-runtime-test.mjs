import fs from 'node:fs';
import assert from 'node:assert/strict';
import {DatabaseSync} from 'node:sqlite';
import {bindHost} from './generated/binding.mjs';
import {createRegexpService} from './regexp-service.mjs';
import {createJSONService} from './json-service.mjs';
import {createD1Service} from './d1-service.mjs';
const database=new DatabaseSync(':memory:');
database.exec("create table sample(id integer primary key,value text);insert into sample values(7,'沖縄');");
// Real SQLite execution behind the D1-shaped test adapter; not a remote D1 test.
const DB={prepare(sql){let params=[];return {bind(...values){params=values;return this;},async all(){await Promise.resolve();return {success:true,results:database.prepare(sql).all(...params),meta:{changes:0,last_row_id:0}};}};}};
const module=await WebAssembly.compile(fs.readFileSync(new URL('./results/services.wasm',import.meta.url)));
const services={time:{now:()=>0,'local-epoch':()=>0,'local-offset':()=>0,'local-dst':()=>0},
 regexp:createRegexpService(),json:createJSONService(),d1:createD1Service({DB}),
 rack:{env:()=>({ok:[{name:'REQUEST_METHOD',value:new TextEncoder().encode('POST')}]})}};
const binding=bindHost(module,services,{asyncHost:true});
binding.attach(await WebAssembly.instantiate(module,binding.imports));
const output=await binding.callBytes(new TextEncoder().encode('{"id":7}'));
const value=JSON.parse(new TextDecoder().decode(output));
assert.deepEqual(value,{match:[[1,2],[1,2],null],names:['word'],split:['a','b'],rows:[{value:'沖縄'}],env:{REQUEST_METHOD:'POST'}});
console.log(JSON.stringify({passed:true,checks:['Ruby JSON facade','Regexp metadata/search/split','D1 SQL parameter and row','SQLite execution','Rack fields','JSPI'],output:value}));
database.close();
