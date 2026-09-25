import {text,one,fail} from '../_shared/value.mjs';
function normalize(value,seen,depth){
 if(depth>32)throw fail(400,'JSON nesting exceeds 32');
 if(value===null||typeof value==='boolean'||typeof value==='string')return value;
 if(typeof value==='number'){if(!Number.isFinite(value))throw fail(400,'non-finite JSON number');return value;}
 if(value instanceof ArrayBuffer||ArrayBuffer.isView(value))return text(value);
 if(typeof value!=='object')throw fail(400,'unsupported JSON value');
 if(seen.has(value))throw fail(400,'cyclic JSON value');
 seen.add(value);
 let out;
 if(Array.isArray(value))out=value.map(item=>normalize(item,seen,depth+1));
 else {
  if(Object.getPrototypeOf(value)!==null&&Object.getPrototypeOf(value)!==Object.prototype)throw fail(400,'JSON object required');
  out=Object.create(null);
  for(const [key,item] of Object.entries(value))out[key]=normalize(item,seen,depth+1);
 }
 seen.delete(value);return out;
}
export function read(context,...values){return JSON.stringify(normalize(one(values),new Set(),0));}
