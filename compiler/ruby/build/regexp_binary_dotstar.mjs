// Source-only query. Runtime subjects never enter this process.
import fs from 'node:fs';
import {parse} from '../host/node_modules/oniguruma-parser/dist/parser/parse.js';
const {pattern,flags}=JSON.parse(fs.readFileSync(0,'utf8'));let profile=null;
try{
 const bytes=Buffer.from(pattern,'hex');
 if(Number.isInteger(flags)&&flags>=0&&(flags&~6)===0&&bytes.every(b=>b<128)){
  const ast=parse(bytes.toString('ascii'),{flags:(flags&2?'x':'')+(flags&4?'m':''),rules:{captureGroup:false}});
  const body=ast.body.length===1?ast.body[0].body:[];
  function star(node,dotAll){
   if(node.type==='Group'&&node.body.length===1&&node.body[0].body.length===1){
    if(node.flags?.enable?.dotAll)dotAll=true;
    if(node.flags?.disable?.dotAll)dotAll=false;
    return star(node.body[0].body[0],dotAll);
   }
   return node.type==='Quantifier'&&node.kind==='greedy'&&node.min===0&&node.max===Infinity&&node.body.type==='CharacterSet'&&node.body.kind==='dot'?{dot_all:dotAll}:null;
  }
  if(body.length===3&&body[0].type==='Assertion'&&body[0].kind==='string_start'&&body[2].type==='Assertion'&&['string_end','string_end_newline'].includes(body[2].kind)){
   const found=star(body[1],ast.flags.dotAll);if(found)profile={...found,final_newline:body[2].kind==='string_end_newline'};
  }
 }
}catch{}
console.log(JSON.stringify(profile));
