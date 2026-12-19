import {stringOptions} from "../compile_options.mjs";
import {instrument} from '../instrument_wasm.mjs';
import {observeInstances} from '../observe_instances.mjs';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {resolve, join} from 'node:path';
import {fileURLToPath, pathToFileURL} from 'node:url';
import {execFileSync} from 'node:child_process';

const release=resolve(process.argv[2]), app=fileURLToPath(new URL('./app.rb',import.meta.url));
const {instantiate}=await import(pathToFileURL(join(release,'app.mjs')));
const bytes=readFileSync(join(release,'app.wasm'));
const gc=process.argv[3]==='--gc';
const builtins=process.argv[3]!=='--byte-strings';
const plain=await WebAssembly.compile(bytes);
const builtinNames=module=>WebAssembly.Module.imports(module).filter(i=>i.module==='wasm:js-string').map(i=>i.name);
assert.equal(builtinNames(plain).length>0,builtins);
const wasm=builtins ? await WebAssembly.compile(instrument(bytes).wasm,stringOptions) : plain;
assert.deepEqual(builtinNames(wasm),[]);
assert.ok(!WebAssembly.Module.imports(wasm).some(i=>i.module==='wasm:js/string-constants'));
if(builtins){
  const constants=WebAssembly.Module.imports(plain).filter(i=>i.module==='wasm:js/string-constants');
  assert.ok(constants.some(i=>i.kind==='global' && i.name===':🍓'));
  const noConstants=await WebAssembly.compile(bytes,{builtins:['js-string']});
  await assert.rejects(instantiate(noConstants), /String Builtins/);
  await assert.rejects(instantiate(plain), /String Builtins/);
  const fromBytes=await instantiate(bytes);
  const reply=await fromBytes.call({PATH_INFO:'/echo',QUERY_STRING:'🍓'});
  assert.equal(Buffer.from(reply.body).toString(),'🍓');
}
for (const name of ['write','substitute-ascii','trim-ref']) {
  assert.equal(WebAssembly.Module.imports(wasm).some(i=>i.module==='chiburu:text/v2' && i.name===name),builtins && !gc);
}
const queries=['あ🍓','a','\uFEFF先頭','a\0b','e\u0301','　','🍓'.repeat(16384)];
const paths=['/length','/copy','/slice','/mutate','/retag','/read-gsub','/binary','/echo','/text'];
const substitutions=['/ascii-gsub','/ascii-gsub-bang','/ascii-gsub-size','/binary-gsub'];
const cases=paths.flatMap(path=>queries.map(text=>({path,text})));
cases.push({path:'/resident',text:'abcdef'.repeat(128)});
const spans=['/retag-valid','/retag-edit','/range','/spans','/byte-access'];
for(const path of spans){
  for(const text of [...queries, 'abcde'.repeat(2048)]) cases.push({path,text});
  for(const hex of ['ffc08000','f09f8d','c3a9ff']) cases.push({path,hex});
}
for (const text of ["", " ".repeat(8000), "   abc\0\t", " \t\n\v\f\r ", "   🍓猫", "\u00a0\u3000", "\uFEFF"]) {
  cases.push({path:"/trim",text}, {path:"/copy",text});
}
cases.push(...['/length','/copy','/slice','/echo','/text'].map(path=>({path,text:''})));
for (const path of ['/length','/slice','/mutate','/binary','/echo']) cases.push({path,hex:'ffc08000'});
for (const path of substitutions) {
  for (const text of ['', 'no match 🍓', 'é&沖縄🍓<>終', '\uFEFF&\0&', '<🍓'.repeat(2048)]) {
    cases.push({path,text});
  }
  cases.push({path,hex:'ff263cc0803e00'});
}
for (const text of ['ab', '🍓', 'あい', 'éé', 'x猫&', 'x'.repeat(31)+'🍓']) cases.push({path:'/rejoin',text});
for (const hex of ['ffc08000','f09f8d','eda080','c3a9ff']) {
  for (const path of ['/retag','/rejoin']) cases.push({path,hex});
}
for(const path of ['/chain','/chain-alias','/chain-mutate','/chain-byte']){
  for(const text of ['', 'abc', '川🍓', 'a\0b']) cases.push({path,text});
  cases.push({path,hex:'ffc08000'});
}
const oracle=String.raw`
require 'json'
module Chiburu
  def self.run(app); @app = app; end
  def self.app; @app; end
end
load ARGV.fetch(0)
puts JSON.generate(JSON.parse(STDIN.read).map { |r|
  s=r['hex'] ? [r['hex']].pack('H*').force_encoding('UTF-8') : r.fetch('text')
  st, _, chunks=Chiburu.app.call({'QUERY_STRING'=>s,'PATH_INFO'=>r.fetch('path')})
  [st,chunks.join.unpack1('H*')]
})
`;
const expected=JSON.parse(execFileSync(process.env.RUBY || 'ruby',['-e',oracle,app],{input:JSON.stringify(cases),maxBuffer:8*1024*1024}));

const writes=[];
const instances=[];
let substitutionsOnHost=0;
const restore = observeInstances({instance: instance => {
  if(builtins) {
    assert.equal(instance.exports.__chiburu_text, undefined);
    instances.push(instance.exports);
  }
}, imports: imports => {
  assert.equal(imports['wasm:js-string'],undefined);
  if(gc){
    assert.equal(imports['chiburu:text/v2'],undefined);
    const bridge=imports['chiburu:bridge/v1'], write=bridge.write;
    const substitute=bridge['substitute-ascii'];
    bridge['substitute-ascii']=(...args)=>{substitutionsOnHost++;return substitute(...args);};
    bridge.write=(s,p,n,state)=>{writes.push(n);return write(s,p,n,state);};
  }
  const text=imports?.['chiburu:text/v2'];
  if(text){
    if(builtins) {
      assert.equal(text.get,undefined);
      assert.equal(text['keep-ref'],undefined);
      assert.equal(text.size(0x20000010),-1,'reject invalid input IDs');
    }
    const sizes=new Set(), size=text.size;
    text.size=id=>{
      assert.ok(!sizes.has(id),'reuse the validated byte count for a fixed field');
      sizes.add(id);
      return size(id);
    };
    const characters=text.characters;
    text.characters=id=>{
      assert.equal(id >>> 30,0,'ASCII length must use the byte count');
      return characters(id);
    };
    const write=text.write;
    text.write=(id,ptr,size)=>{writes.push(size);return write(id,ptr,size);};
    const substitute=text['substitute-ascii'];
    text['substitute-ascii']=(id,ptr)=>{substitutionsOnHost++;return substitute(id,ptr);};
  }
}});
try{
  const api=await instantiate(wasm);
  // Pin the differences documented in ruby-compatibility.md even if
  // both storage implementations change together.
  const trim = async value => {
    const {status, body} = await api.call({PATH_INFO:'/trim', QUERY_STRING:value});
    assert.equal(status, 200);
    return Buffer.from(body);
  };
  const examples = new Map([
    ['\0a\0', ['\0a\0', '\0a', '\0a', '2', 'ASCII-8BIT', '\0a', '\0a\0']],
    ['é   ', ['é   ', 'é ', 'é ', '2', 'ASCII-8BIT', 'é', 'é   ']],
  ]);
  for (const text of [...examples.keys(), ' 沖縄  ', ' 🍓    ', '🍓 猫\0 '.repeat(3), ' x\uFEFF  ']) {
    const result = await trim(text);
    assert.deepEqual(result, await trim(Buffer.from(text)), text);
    if (examples.has(text)) assert.deepEqual(result.toString().split('|'), examples.get(text));
  }
  // A shared instance accumulates counters across requests.
  const previous = name => gc ? instances[0]['__chiburu_count_' + name].value : 0n;
  for(const [i,row] of cases.entries()){
    const concat=previous('builtin_concat'), constants=previous('string_constants');
    const query=row.hex?Buffer.from(row.hex,'hex'):row.text;
    const before=writes.length;
    const callsBefore=substitutionsOnHost;
    const {status,body}=await api.call({PATH_INFO:row.path,QUERY_STRING:query});
    assert.deepEqual([status,Buffer.from(body).toString('hex')],expected[i],row.path+' query '+i);
    if(builtins && row.path==='/resident'){
      assert.deepEqual(writes.slice(before),[row.text.length],'slices reuse the span read by index');
    }
    if(builtins && row.path==='/chain' && row.text){
      const counters=instances.at(-1);
      assert.ok(counters.__chiburu_count_string_constants.value-constants>=3n);
      assert.equal(counters.__chiburu_count_builtin_concat.value-concat,4n);
      if(!gc) assert.equal(counters.__chiburu_count_string_results.value,1n,'only the final concatenation escapes');
    }
    if(builtins && row.text?.length>1000){
      const count=writes.slice(before).filter(n=>n===Buffer.byteLength(row.text)).length;
      if(['/length','/copy','/text','/range','/spans','/retag-valid'].includes(row.path)){
        assert.equal(count,0,row.path+' expanded query bytes');
      }
      if(row.path==='/byte-access' && row.text.length===Buffer.byteLength(row.text)){
        assert.equal(count,0,'ASCII byte access expanded the query');
      }
      if(row.path==='/slice')assert.equal(count,1,'byteslice must access the byte representation once');
    }
    if(builtins && row.path==='/read-gsub'){
      assert.equal(substitutionsOnHost-callsBefore,1,'byte access keeps the JS reference');
      const size=Buffer.byteLength(row.text);
      assert.deepEqual(writes.slice(before),size===row.text.length ? [] : [size],'only non-ASCII needs a byte span');
    }
    if(builtins && substitutions.includes(row.path)) {
      const useHostSubstitution=row.text!==undefined && row.path!=='/binary-gsub';
      assert.equal(substitutionsOnHost>callsBefore,useHostSubstitution,row.path+' selected the wrong substitution');
      if(useHostSubstitution && row.path==='/ascii-gsub-size') {
        assert.deepEqual(writes.slice(before),[],'substitution and length need no UTF-8 materialization');
      }
      if(row.text==='é&沖縄🍓<>終' && row.path==='/ascii-gsub') {
        assert.deepEqual(writes.slice(before),[body.length],'encode only the escaped response');
      }
    }
  }
  const fetch = (path, query, method='GET') => api.fetch(
    new Request('https://example.org'+path,{method}),
    {fields:{PATH_INFO:path,QUERY_STRING:query}});
  if(builtins) {
    for (const text of ['a', '沖縄🍓', 'x\0y']) {
      const offered=previous('string_offers');
      const response = await fetch('/chain', text);
      assert.equal(await response.text(), '始[' + text + ']:' + text + ':🍓');
      const counters = instances.at(-1);
      assert.equal(counters.__chiburu_count_string_results.value, 0n, 'HTTP result remains an externref');
      assert.equal(counters.__chiburu_count_string_offers.value - offered, 1n);
    }
  }
  for(const text of ['', 'abc', '\uFEFF猫🍓\0', '🍓'.repeat(2048)]) {
    for(const path of ['/echo','/mixed','/staged']) {
      const canonical=await api.call({PATH_INFO:path,QUERY_STRING:text});
      const before=writes.length;
      const result=await fetch(path,text);
      assert.equal(result.status,200);
      assert.equal(result.headers.has('content-type'),false);
      assert.deepEqual(new Uint8Array(await result.arrayBuffer()),canonical.body,path);
      assert.equal(writes.length,before,'fetch materialized text in Wasm for '+path);
    }
  }
  assert.equal((await fetch('/echo','猫','HEAD')).body,null);
  const binary=Uint8Array.of(255,0,128);
  assert.deepEqual(new Uint8Array(await (await fetch('/echo',binary)).arrayBuffer()),binary);
  await assert.rejects(fetch('/edit','ascii'), /Guest exception/);
  // Canonical body length must be checked even if the whole response is a handle.
  await assert.rejects(fetch('/staged','x'.repeat(262144)), /Guest exception/);
  if(gc) assert.equal(instances.length,1);
  if(builtins) {
    const calls={};
    for(const name of ['equals','test','concat','length','charCodeAt','codePointAt','substring']){
      calls[name]=instances.reduce((n,ex)=>n+Number(ex['__chiburu_count_builtin_'+name]?.value??0),0);
      assert.ok(calls[name]>0,'did not execute wasm:js-string.'+name);
    }
    console.log(JSON.stringify({builtin_calls:calls}));
  }
  console.log(JSON.stringify({cruby_cases:cases.length,query_bytes:Buffer.byteLength(queries.at(-1)),
    host_substitutions:substitutionsOnHost,
    ...(builtins && {full_query_materializations:{length:0,copy:0,text:0,slice:1}})}));
}finally{restore();}
