// Both pattern and subject must be literal values derived from program IR.
import fs from 'node:fs';
import {createRegexpService} from '../host/regexp-service.mjs';
const row=JSON.parse(fs.readFileSync(0,'utf8'));
const decode=hex=>new TextDecoder('utf-8',{fatal:true}).decode(Buffer.from(hex,'hex'));
const result=createRegexpService()[row.operation](decode(row.pattern),row.flags,decode(row.subject),BigInt(row.offset));
console.log(JSON.stringify(result,(_,v)=>typeof v==='bigint'?Number(v):v));
