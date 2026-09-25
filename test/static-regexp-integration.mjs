import fs from 'node:fs';
import {pathToFileURL} from 'node:url';
import assert from 'node:assert/strict';
import {runVm} from '../worker-runtime.mjs';
import {openServices} from '../services.mjs';
import {regexpHost} from '../regexp-host.mjs';
const dir=process.argv[2],{default:entries}=await import(pathToFileURL(dir+'/regexp.mjs'));
const match=regexpHost(entries),decoder=new TextDecoder();
const context=openServices({regexpMatch:match}).forRequest(new Request('https://example.test/'));
let observed,scopePassed=false;
runVm(new WebAssembly.Module(fs.readFileSync(dir+'/app.wasm')),fs.readFileSync(dir+'/app.mrb'),(operation,resource,args)=>{
 const name=decoder.decode(resource);
 if(operation==='read')return context.call(operation,resource,args);
 if(operation==='write'&&name==='test://scope'){scopePassed=decoder.decode(args)==='passed';return null;}
 if(operation==='write'&&name==='test://result'){observed=args;return null;}
 throw Error('unexpected resource '+name);
});
assert.deepEqual(observed.map(x=>x instanceof Uint8Array?decoder.decode(x):x),['あ😀',[3,10],'前','後']);
assert.equal(scopePassed,true);
console.log('Chiburu static Regexp integration passed');
