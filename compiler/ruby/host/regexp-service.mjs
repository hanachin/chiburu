import {toRegExpDetails,EmulatedRegExp} from 'oniguruma-to-es';
import {parse} from 'oniguruma-parser/parser';
import {createRegexpOperations} from './regexp-algorithms.mjs';
const text=new TextEncoder();
const spans=value=>value===null?null:value.map(pair=>pair===null?null:{start:BigInt(pair[0]),end:BigInt(pair[1])});
export function createRegexpService(){
  const operations=createRegexpOperations(()=>toRegExpDetails,()=>({parse}),()=>EmulatedRegExp);
  return {
    metadata:(...args)=>{
      const [options,encoding,fixed,names,captures]=operations.metadata(...args);
      return {ok:{options:BigInt(options),encoding,fixed,names,captures:Object.entries(captures).map(([name,indices])=>({name,indices:indices.map(BigInt)}))}};
    },
    test:(...args)=>({ok:operations.test(...args)}),
    search:(...args)=>({ok:spans(operations.search(...args))}),
    split:(...args)=>{
      const [fields,lastMatch]=operations.split(...args);
      return {ok:{fields:fields.map(s=>text.encode(s)),'last-match':spans(lastMatch)}};
    }
  };
}
