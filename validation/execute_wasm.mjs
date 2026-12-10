// Test-only driver. Analysis has already finished before any request is constructed.
import fs from 'node:fs';
const [modulePath,requestsPath]=process.argv.slice(2);
const mod=new WebAssembly.Module(fs.readFileSync(modulePath));
const imports=WebAssembly.Module.imports(mod);fs.writeFileSync(modulePath+".imports.json",JSON.stringify(imports));
if(imports.length)throw new Error("Unexpected imports in diagnostic scalar application");
function word(n){const b=Buffer.alloc(4);b.writeUInt32LE(n>>>0);return b;}
function request(row){if(row.raw_hex!==undefined)return Buffer.from(row.raw_hex,'hex');const fields=row.fields.map(([k,v])=>[Buffer.from(k,'hex'),Buffer.from(v,'hex')]);const body=Buffer.from(row.body??'','hex');return Buffer.concat([word(fields.length),...fields.flatMap(([k,v])=>[word(k.length),k,word(v.length),v]),word(body.length),body]);}
let results=[];
for(const row of JSON.parse(fs.readFileSync(requestsPath,'utf8'))){const ex=new WebAssembly.Instance(mod,{}).exports;let p=0;try{const input=request(row);p=ex.alloc_input(input.length);new Uint8Array(ex.memory.buffer).set(input,p);const [status,ptr,len]=ex.wit_call(p,input.length);const hex=Buffer.from(ex.memory.buffer,ptr,len).toString('hex');const again=ex.wit_call(p,input.length);results.push({id:row.id,status,hex,second_status:again[0],second_length:again[2]});}catch(e){results.push({id:row.id,trap:e.name});}}
process.stdout.write(JSON.stringify(results));
