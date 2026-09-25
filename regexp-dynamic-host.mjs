import compiler from './tools/regexp-compile.cjs';
import {regexpHost} from './regexp-host.mjs';
const decoder=new TextDecoder('utf-8',{fatal:true});
export function dynamicRegexpHost(initial=[]){
 const entries=initial.map(entry=>({...entry}));
 let matcher=regexpHost(entries);
 const match=(...args)=>matcher(...args);
 match.test=(...args)=>matcher.test(...args);
 match.entries=entries;
 match.pattern=(source,options=0)=>{
  if(source instanceof Uint8Array)source=decoder.decode(source);
  if(typeof source!=='string'||!source.isWellFormed())throw Error('expected UTF-8 String');
  if(!Number.isInteger(options)||options<0||(options&~7)!==0)throw Error('unsupported Regexp options');
  const flags=(options&1?'i':'')+(options&2?'x':'')+(options&4?'m':'');
  const existing=entries.findIndex(entry=>entry.source===source&&[...entry.flags].sort().join('')===[...flags].sort().join(''));
  if(existing>=0)return existing;
  // The registry belongs to one request (or one build-time capture).
  const entry=compiler.compile([{source,flags}])[0];entry.id=entries.length;
  entries.push(entry);matcher=regexpHost(entries);return entry.id;
 };
 match.forRequest=()=>dynamicRegexpHost(initial);
 return match;
}
