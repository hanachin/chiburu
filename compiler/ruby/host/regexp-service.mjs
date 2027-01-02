import {toRegExpDetails,EmulatedRegExp} from 'oniguruma-to-es';
import {parse} from 'oniguruma-parser/parser';
import {replaceRegexp,searchRegexpBytes} from './regexp-replace.mjs';
import {createRegexpOperations} from './regexp-algorithms.mjs';
const text=new TextEncoder();
const spans=value=>value===null?null:value.map(pair=>pair===null?null:{start:BigInt(pair[0]),end:BigInt(pair[1])});
export function createRegexpService(){
  const operations=createRegexpOperations(()=>toRegExpDetails,()=>({parse}),()=>EmulatedRegExp);
  const pattern=(s,o)=>[operations.splitPattern(s,o),i=>i,new Map(Object.entries(operations.metadata(s,o)[4]))];
  // Interpolated patterns only become known here. Enforce the same
  // restrictions as byte_compatible_pattern before matching high bytes
  // against their private-use stand-ins. Reject unsupported input instead
  // of running a Unicode-sensitive expression on the mapped subject.
  const bytePattern=(s,o)=>{
    const unsupported=()=>{throw Error('unsupported binary Regexp pattern');};
    if((o!==0&&o!==4)||/[^\x00-\x7f]/u.test(s))unsupported();
    for(let i=0;i<s.length;i++){
      if(s[i]==='\\'){
        const escaped=s[++i];
        const digit=/[1-9]/u.test(escaped)&&!/[0-9]/u.test(s[i+1]);
        if(!escaped||(/[a-zA-Z0-9]/u.test(escaped)&&!digit&&!'nrtfvdswDSWAZzbB'.includes(escaped)))unsupported();
      }else if(s[i]==='('&&s[i+1]==='?'){
        if(!['?:','?!','?=','?-mix:','?m-ix:'].some(prefix=>s.startsWith(prefix,i+1)))unsupported();
      }else if(s[i]==='['&&':.='.includes(s[i+1]))unsupported();
    }
    return pattern(s,o);
  };
  return {
    metadata:(...args)=>{
      const [options,encoding,fixed,names,captures]=operations.metadata(...args);
      return {ok:{options:BigInt(options),encoding,fixed,names,captures:Object.entries(captures).map(([name,indices])=>({name,indices:indices.map(BigInt)}))}};
    },
    "search-bytes":(...args)=>searchRegexpBytes(bytePattern,...args),
    replace:(...args)=>replaceRegexp(pattern,...args),
    "replace-bytes":(...args)=>replaceRegexp(bytePattern,...args,true),
    test:(...args)=>({ok:operations.test(...args)}),
    search:(...args)=>({ok:spans(operations.search(...args))}),
    split:(...args)=>{
      const [fields,lastMatch]=operations.split(...args);
      return {ok:{fields:fields.map(s=>text.encode(s)),'last-match':spans(lastMatch)}};
    }
  };
}
