// Compiler input contains pattern source only, never a request subject.
import fs from 'node:fs';
import {parse} from '../host/node_modules/oniguruma-parser/dist/parser/parse.js';
const {pattern,flags}=JSON.parse(fs.readFileSync(0,'utf8'));let result=null;
try{
 const bytes=Buffer.from(pattern,'hex');
 if(!Number.isInteger(flags)||flags<0||(flags&~7)!==0||!bytes.every(b=>b<128))throw Error();
 const ast=parse(bytes.toString('ascii'),{flags:(flags&1?'i':'')+(flags&2?'x':'')+(flags&4?'m':''),rules:{captureGroup:false}});
 const check=words=>{if(words.length>4096||words.some(w=>w.length>32))throw Error();return words;};
 const product=(a,b)=>check(a.flatMap(x=>b.map(y=>x+y)));
 const char=(n,ignoreCase)=>{if(n>127)throw Error();const c=String.fromCharCode(n);return ignoreCase&&/[a-z]/i.test(c)?[c,c.toLowerCase()===c?c.toUpperCase():c.toLowerCase()]:[c];};
 function node(n,ic){
  switch(n.type){
   case 'Character':return char(n.value,ic);
   case 'CharacterClassRange':{let a=[];if(n.max.value>127)throw Error();for(let i=n.min.value;i<=n.max.value;i++)a.push(...char(i,ic));return a;}
   case 'CharacterClass':if(n.negate||n.kind!=='union')throw Error();return check(n.body.flatMap(x=>node(x,ic)));
   case 'CharacterSet':{const sets={digit:'0123456789',hex:'0123456789abcdefABCDEF',word:'0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_',space:'\t\n\v\f\r '};if(n.negate||!sets[n.kind])throw Error();return [...sets[n.kind]];}
   case 'Group':{if(n.atomic)throw Error();if(n.flags?.enable?.ignoreCase)ic=true;if(n.flags?.disable?.ignoreCase)ic=false;return check(n.body.flatMap(alt=>sequence(alt.body,ic)));}
   case 'Quantifier':{
    // Repetition of single-byte atoms has an unambiguous greedy order.
    if(!Number.isInteger(n.max)||n.max>32||n.min<0)throw Error();const atom=node(n.body,ic);if(atom.some(w=>w.length!==1))throw Error();
    const counts=Array.from({length:n.max-n.min+1},(_,i)=>n.min+i);if(n.kind==='greedy')counts.reverse();else if(n.kind!=='lazy')throw Error();
    return check(counts.flatMap(count=>{let words=[''];for(let i=0;i<count;i++)words=product(words,atom);return words;}));
   }
   default:throw Error();
  }
 }
 function sequence(body,ic){return body.reduce((words,n)=>product(words,node(n,ic)),['']);}
 let start,end,words=[];
 for(const alt of ast.body){
  const body=[...alt.body];let left='none',right='none';
  if(body[0]?.type==='Assertion' && ['string_start','line_start'].includes(body[0].kind)){
   left=body.shift().kind==='string_start'?'string':'line';
  }
  if(body.at(-1)?.type==='Assertion'){
   const kinds={string_end:'string',string_end_newline:'newline',line_end:'line'};right=kinds[body.pop().kind];if(!right)throw Error();
  }
  if(start!==undefined&&(left!==start||right!==end))throw Error();start=left;end=right;words.push(...sequence(body,ast.flags.ignoreCase));check(words);
 }
 if(words.length&&words.every(w=>w.length))result={words:[...new Set(words)].map(w=>Buffer.from(w,'ascii').toString('hex')),start,end};
}catch{}
console.log(JSON.stringify(result));
