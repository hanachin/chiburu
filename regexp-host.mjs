// Native JS matching only: compilation/translation belongs to the build tools.
const encoder=new TextEncoder(),decoder=new TextDecoder('utf-8',{fatal:true});
export function regexpHost(entries){
 const patterns=entries.map(entry=>new RegExp(entry.pattern,entry.jsFlags));
 function execute(id,input,start){
  if(!Number.isInteger(id)||id<0||id>=patterns.length)throw Error('unknown static Regexp');
  const subject=typeof input==='string'?input:decoder.decode(input);
  if(!subject.isWellFormed())throw Error('invalid Unicode string');
  if(!Number.isInteger(start)||start<0)throw Error('invalid UTF-8 byte offset');
  let byte=0,unit=0;
  const offsets=new Map([[0,0]]);
  for(const cp of subject){byte+=encoder.encode(cp).length;unit+=cp.length;offsets.set(unit,byte);}
  if(start>byte)return null;
  const index=[...offsets].find(([,offset])=>offset===start)?.[0];
  if(index===undefined)throw Error('offset is inside a UTF-8 character');
  const re=patterns[id];re.lastIndex=index;
  const result=re.exec(subject);
  if(!result)return null;
  return result.indices.map(pair=>pair?pair.map(value=>{
   if(!offsets.has(value))throw Error('match splits a Unicode character');
   return offsets.get(value);
  }):null);
 }
 function test(id,input,pos=0){
  if(!Number.isInteger(id)||id<0||id>=patterns.length)throw Error('unknown static Regexp');
  const subject=typeof input==='string'?input:decoder.decode(input);
  if(!subject.isWellFormed())throw Error('invalid Unicode string');
  if(!Number.isInteger(pos))throw Error('invalid character offset');
  const points=[...subject];
  if(pos<0)pos+=points.length;
  if(pos<0||pos>points.length)return false;
  const re=patterns[id];re.lastIndex=points.slice(0,pos).join('').length;
  return re.test(subject);
 }
 const match=(id,input,start=0)=>execute(id,input,start);
 match.test=test;
 return match;
}
