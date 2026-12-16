import {stringOptions} from "./compile_options.mjs";
// Test-only deterministic Host provider. No request or Host outcome enters compilation.
import fs from 'node:fs';
import {textStorage} from '../compiler/ruby/host/text-storage.mjs';
const [path,casesPath,mode]=process.argv.slice(2),mod=new WebAssembly.Module(fs.readFileSync(path), stringOptions);
const services=WebAssembly.Module.imports(mod).filter(i=>i.module!=='chiburu:text/v2');
if (mode === '--reject-imports' && services.length) {
  throw new Error('Expected a Wasm module without imports');
}
function word(n){let b=Buffer.alloc(4);b.writeUInt32LE(n>>>0);return b;}
let results=[];
for(const row of JSON.parse(fs.readFileSync(casesPath))){let ex,calls=[];let imports={'chiburu:text/v2':textStorage(()=>ex.memory).imports};
 for(const {module,name}of services){imports[module]??={};imports[module][name]=(p,n)=>{if(n<0)n=~n;calls.push({module,name,hex:Buffer.from(ex.memory.buffer,p,n).toString('hex')});const a=row.host[calls.length-1];if(!a)throw new Error('UnexpectedHostCall');const b=Buffer.from(a.hex??'','hex');let ptr=ex.alloc_input(b.length);new Uint8Array(ex.memory.buffer).set(b,ptr);return[a.status??0,a.pointer??ptr,a.length??b.length];};}
 ex=new WebAssembly.Instance(mod,imports).exports;
 try{let input=Buffer.from(row.raw_hex??'0000000000000000','hex'),p=ex.alloc_input(input.length);new Uint8Array(ex.memory.buffer).set(input,p);let[s,o,n]=ex.wit_call(p,input.length);const hex=Buffer.from(ex.memory.buffer,o,n).toString('hex');const first_call_count=calls.length;const second=ex.wit_call(p,input.length);results.push({id:row.id,status:s,hex,calls,first_call_count,second_call_count:calls.length,second_status:second[0],second_length:second[2]});}catch(e){results.push({id:row.id,trap:e.name,calls});}
}
process.stdout.write(JSON.stringify(results));
