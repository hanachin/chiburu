// This compiler query accepts pattern source only, never request subjects.
import fs from 'node:fs';
import {parse} from '../host/node_modules/oniguruma-parser/dist/parser/parse.js';
const {source_hex,options,group_index}=JSON.parse(fs.readFileSync(0,'utf8'));
const bytes=Buffer.from(source_hex,'hex');
let result=false,alphabet=null,byteset=null,blocked=null,single=null,fixed=null;
try{if(Number.isInteger(options)&&options>=0&&(options&~6)===0&&bytes.every(b=>b<128)){
 const ast=parse(bytes.toString('ascii'),{flags:(options&2?'x':'')+(options&4?'m':''),rules:{captureGroup:false}});
 // A present capture with exactly CLASS CLASS* has a finite alphabet.
 // Reject inline option changes anywhere, including flags around subroutines.
 if(Number.isInteger(group_index)&&group_index>=0){
   const all=[];function visit(n){if(!n||typeof n!=='object')return;if(n.type)all.push(n);for(const v of Object.values(n))visit(v)}visit(ast);
   function chars(n){
     if(n.type==='Character'&&n.value<128)return [n.value];
     if(n.type==='CharacterClassRange'&&n.min.value>=0&&n.max.value<128)return Array.from({length:n.max.value-n.min.value+1},(_,i)=>n.min.value+i);
     if(n.type==='CharacterClass'&&n.kind==='union'&&!n.negate){const xs=n.body.map(chars);if(xs.every(Boolean))return [...new Set(xs.flat())]}
     return null;
   }
   function consumed(n){
     const cs=chars(n);if(cs)return cs;
     if(n.type==='CharacterSet'&&!n.negate&&['digit','hex'].includes(n.kind))return [...(n.kind==='hex'?'0123456789abcdefABCDEF':'0123456789')].map(c=>c.charCodeAt(0));
     if(n.type==='Quantifier')return consumed(n.body);
     if(['Alternative','Group','CapturingGroup'].includes(n.type)&&!n.flags){const xs=n.body.map(consumed);return xs.every(Boolean)?[...new Set(xs.flat())]:null}
     return null;
   }
   if(!all.some(n=>n.type==='Directive'||n.type==='Group'&&n.flags)){
     if(group_index){const q=all.filter(n=>n.type==='CapturingGroup'&&n.number===group_index);if(q.length===1)byteset=consumed(q[0])}
     else if(ast.body.length===1){const seq=ast.body[0].body;
       if(seq.length===2&&seq[0].type==='LookaroundAssertion'&&seq[0].kind==='lookahead'&&seq[0].negate&&seq[1].type==='CharacterSet'&&seq[1].kind==='dot'){
          blocked=[...new Set(seq[0].body.flatMap(alt=>alt.body.length===1?(chars(alt.body[0])||[]):[]))];
          // A longer alternative is redundant only when its first atom is
          // already excluded by an unconditional one-character alternative.
          if(!all.some(n=>n.type==='CapturingGroup')&&seq[0].body.every(alt=>alt.body.length && chars(alt.body[0])?.every(c=>blocked.includes(c))))
            single=Array.from({length:256},(_,i)=>i).filter(i=>!blocked.includes(i)&&(i!==10||(options&4)));

       }
     }
   }
   if(group_index===0&&ast.body.length===1){
     let atoms=ast.body[0].body,group=false;
     if(atoms.length===1&&atoms[0].type==='CapturingGroup'&&atoms[0].body.length===1){
       group=true;atoms=atoms[0].body[0].body;
     }
     const universe=Array.from({length:256},(_,i)=>i);
     function byteclass(n){
       const cs=chars(n);if(cs)return cs;
       if(n.type==='CharacterSet'&&['hex','digit'].includes(n.kind)){
         const v=n.kind==='hex'?'0123456789abcdefABCDEF':'0123456789';
         return universe.filter(i=>v.includes(String.fromCharCode(i))!==!!n.negate);
       }
       return null;
     }
     if(atoms.length>0&&atoms.length<=16){
       const sets=atoms.map(byteclass);if(sets.every(v=>v&&v.length))fixed={sets,capture:group};
     }
   }
   const groups=all.filter(n=>n.type==='CapturingGroup'&&n.number===group_index);
   if(groups.length===1&&!all.some(n=>n.type==='Directive'||n.type==='Group'&&n.flags)&&groups[0].body.length===1){
     const seq=groups[0].body[0].body;if(seq.length===2&&seq[1].type==='Quantifier'){
       const head=chars(seq[0]),tail=chars(seq[1].body);if(head&&tail)alphabet=[head,tail];
     }
   }
 }
 function safe(n){
  switch(n.type){
   case 'Character':return n.value<128;
   case 'CharacterClassRange':return safe(n.min)&&safe(n.max);
   case 'CharacterClass':return !n.negate&&n.kind==='union'&&n.body.every(safe);
   case 'CharacterSet':return !n.negate&&['digit','hex','word','space'].includes(n.kind);
   case 'Assertion':return ['string_start','string_end','string_end_newline'].includes(n.kind);
   case 'Quantifier':return safe(n.body);
   case 'Alternative':return n.body.every(safe);
   case 'CapturingGroup':return !n.isSubroutined&&n.body.every(safe);
   case 'Group':return !n.flags?.enable?.ignoreCase&&!n.flags?.ignoreCase&&n.body.every(safe);
   default:return false;
  }
 }
 result=ast.body.every(alt=>alt.body[0]?.type==='Assertion'&&alt.body[0].kind==='string_start'&&
  alt.body.at(-1)?.type==='Assertion'&&['string_end','string_end_newline'].includes(alt.body.at(-1).kind)&&safe(alt));
}}catch{result=false;}
console.log(JSON.stringify({anchored_ascii_subject:result,capture_alphabet:alphabet,capture_bytes:byteset,excluded_starts:blocked,single_binary_bytes:single,fixed_binary:fixed}));
