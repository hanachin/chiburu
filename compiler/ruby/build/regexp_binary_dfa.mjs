// A whole-string acceptance proof for binary Ruby strings. No request subjects.
import fs from 'node:fs';
import {parse} from '../host/node_modules/oniguruma-parser/dist/parser/parse.js';
const {source,flags}=JSON.parse(fs.readFileSync(0,'utf8')),raw=Buffer.from(source,'hex');
function compile(){
 if(![0,32].includes(flags)||raw.some(x=>x>127)||raw.length>512)return null;
 const ast=parse(raw.toString('ascii'),{rules:{captureGroup:false}}),root=ast.body[0]?.body;
 if(ast.body.length!==1||root?.[0]?.kind!=='string_start'||root?.at(-1)?.kind!=='string_end')return null;
 const U=Array.from({length:256},(_,i)=>i),nodes=[],fail=()=>{throw new Error('outside proof')};
 const fresh=()=>{if(nodes.length>=128)fail();nodes.push([]);return nodes.length-1};
 const edge=(s,t,mask)=>nodes[s].push([t,mask]);
 function chars(n){
   if(n.type==='Character'&&n.value<128)return [n.value];
   if(n.type==='CharacterClassRange'&&n.min.type==='Character'&&n.max.type==='Character'&&n.max.value<128)return U.filter(c=>c>=n.min.value&&c<=n.max.value);
   if(n.type==='CharacterClass'&&n.kind==='union'){const set=new Set(n.body.flatMap(chars));return U.filter(c=>set.has(c)!==!!n.negate)}
   if(n.type==='CharacterSet'&&['hex','digit','dot'].includes(n.kind)){const set=n.kind==='dot'?U.filter(c=>c!==10):[...(n.kind==='hex'?'0123456789ABCDEFabcdef':'0123456789')].map(c=>c.charCodeAt(0));return U.filter(c=>set.includes(c)!==!!n.negate)}
   return fail();
 }
 function seq(body,s,t){let at=s;for(const x of body){const next=fresh();node(x,at,next);at=next}edge(at,t,null)}
 function node(n,s,t){
   if(n.type==='Group'&&!n.atomic&&!n.flags){for(const alt of n.body){if(alt.type!=='Alternative')fail();const p=fresh();edge(s,p,null);seq(alt.body,p,t)}return}
   if(n.type==='Assertion'&&n.kind==='string_end'){edge(s,t,'eof');return}
   if(n.type==='Quantifier'&&['greedy','lazy'].includes(n.kind)&&n.min<=8&&(n.max===Infinity||n.max<=8)){
     let p=s;for(let i=0;i<n.min;i++){const q=fresh();node(n.body,p,q);p=q}
     if(n.max===Infinity){edge(p,t,null);const q=fresh();node(n.body,p,q);edge(q,p,null)}
     else{for(let i=n.min;i<n.max;i++){edge(p,t,null);const q=fresh();node(n.body,p,q);p=q}edge(p,t,null)}return;
   }
   edge(s,t,new Set(chars(n)));
 }
 const begin=fresh(),end=fresh();seq(root.slice(1,-1),begin,end);
 const masks=nodes.flat().map(x=>x[1]).filter(x=>x instanceof Set),columns=[],keys=new Map();
 const byteMap=U.map(c=>{const k=masks.map(m=>Number(m.has(c))).join('');if(!keys.has(k)){keys.set(k,columns.length);columns.push(c)}return keys.get(k)});
 function close(values,eof){const visited=new Set(values),work=[...visited];while(work.length){for(const [dest,mask] of nodes[work.pop()])if((mask===null||eof&&mask==='eof')&&!visited.has(dest)){visited.add(dest);work.push(dest)}}return [...visited].sort((a,b)=>a-b)}
 const states=[],index=new Map(),trans=[],accept=[];
 function intern(q){const k=q.join(',');if(!index.has(k)){if(states.length>=128)fail();index.set(k,states.length);states.push(q)}return index.get(k)}
 intern(close([begin],false));
 for(let i=0;i<states.length;i++){const q=states[i];accept.push(Number(close(q,true).includes(end)));for(const c of columns){const dest=[];for(const s of q)for(const [t,m] of nodes[s])if(m instanceof Set&&m.has(c))dest.push(t);trans.push(intern(close(dest,false)))}}
 return {table:Buffer.from([...byteMap,...accept,...trans]).toString('hex'),columns:columns.length,states:states.length};
}
let result=null;try{result=compile()}catch{}console.log(JSON.stringify(result));
