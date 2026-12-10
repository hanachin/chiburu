import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {resolve, join} from 'node:path';
import {fileURLToPath, pathToFileURL} from 'node:url';
import {execFileSync} from 'node:child_process';

const release=resolve(process.argv[2]), app=fileURLToPath(new URL('./app.rb',import.meta.url));
const {instantiate}=await import(pathToFileURL(join(release,'app.mjs')));
const wasm=await WebAssembly.compile(readFileSync(join(release,'app.wasm')));
const useHostStrings=process.argv[3]!=='--byte-strings';
for (const name of ['write','substitute-ascii']) {
  assert.equal(WebAssembly.Module.imports(wasm).some(i=>i.module==='chiburu:text/v1' && i.name===name),useHostStrings);
}
const queries=['あ🍓','a','\uFEFF先頭','a\0b','e\u0301','　','🍓'.repeat(16384)];
const paths=['/length','/copy','/slice','/mutate','/binary','/echo','/text'];
const substitutions=['/ascii-gsub','/ascii-gsub-bang','/ascii-gsub-size','/binary-gsub'];
const cases=paths.flatMap(path=>queries.map(text=>({path,text})));
cases.push(...['/length','/copy','/slice','/echo','/text'].map(path=>({path,text:''})));
for (const path of ['/length','/slice','/mutate','/binary','/echo']) cases.push({path,hex:'ffc08000'});
for (const path of substitutions) {
  for (const text of ['', 'no match 🍓', 'é&沖縄🍓<>終', '\uFEFF&\0&', '<🍓'.repeat(2048)]) {
    cases.push({path,text});
  }
  cases.push({path,hex:'ff263cc0803e00'});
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
const api=await instantiate(wasm);
const writes=[];
let substitutionsOnHost=0;
const original=WebAssembly.instantiate;
WebAssembly.instantiate=async function(mod,imports,...rest){
  const text=imports?.['chiburu:text/v1'];
  if(text){
    const write=text.write;
    text.write=(id,ptr,size)=>{writes.push(size);return write(id,ptr,size);};
    const substitute=text['substitute-ascii'];
    text['substitute-ascii']=(id,ptr)=>{substitutionsOnHost++;return substitute(id,ptr);};
  }
  return original(mod,imports,...rest);
};
try{
  for(const [i,row] of cases.entries()){
    const query=row.hex?Buffer.from(row.hex,'hex'):row.text;
    const before=writes.length;
    const callsBefore=substitutionsOnHost;
    const {status,body}=await api.call({PATH_INFO:row.path,QUERY_STRING:query});
    assert.deepEqual([status,Buffer.from(body).toString('hex')],expected[i],row.path+' query '+i);
    if(useHostStrings && row.text?.length>1000){
      const count=writes.slice(before).filter(n=>n===Buffer.byteLength(row.text)).length;
      if(['/length','/copy','/text'].includes(row.path))assert.equal(count,0,row.path+' expanded query bytes');
      if(row.path==='/slice')assert.equal(count,1,'byteslice must access the byte representation once');
    }
    if(useHostStrings && substitutions.includes(row.path)) {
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
  console.log(JSON.stringify({cruby_cases:cases.length,query_bytes:Buffer.byteLength(queries.at(-1)),
    host_substitutions:substitutionsOnHost,
    ...(useHostStrings && {full_query_materializations:{length:0,copy:0,text:0,slice:1}})}));
}finally{WebAssembly.instantiate=original;}
