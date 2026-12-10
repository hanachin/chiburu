// Compile source constants only. No subject, input request, or match is accepted.
import fs from 'node:fs';
import {createRegexpService} from '../host/regexp-service.mjs';
import {encode} from '../host/codec.mjs';
import {contract} from '../host/generated/binding.mjs';
const row=JSON.parse(fs.readFileSync(0,'utf8'));
const source=new TextDecoder('utf-8',{fatal:true}).decode(Buffer.from(row.source_hex,'hex'));
const m=createRegexpService().metadata(source,row.options).ok;
const metadata=[Number(m.options),m.encoding,m.fixed,m.names,m.captures.map(x=>[x.name,x.indices.map(Number)])];
const [options,encoding,fixed,names,captures]=metadata;
const op=contract.operations.find(o=>o.interface==='regexp'&&o.name==='metadata');
const value={options:BigInt(options),encoding,fixed,names,captures:captures.map(([name,indices])=>({name,indices:indices.map(BigInt)}))};
console.log(JSON.stringify({metadata,wire:Buffer.from(encode(op.result.args[0],value)).toString('hex')}));
