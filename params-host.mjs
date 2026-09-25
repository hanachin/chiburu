export const MAX_BODY_BYTES=1_048_576;
const bad=message=>Object.assign(Error(message),{status:400});
const object=()=>Object.create(null);
const unsafe=key=>['__proto__','constructor','prototype'].includes(key);
// Bracket notation supports objects and arrays of scalar values. Ambiguous
// arrays of objects are rejected rather than silently interpreted differently.
export function formParams(text){
 const out=object();let count=0;
 for(const pair of text.split('&')){
  if(!pair)continue;
  if(++count>1024)throw bad('too many parameters');
  const split=pair.indexOf('='),decode=s=>{try{return decodeURIComponent(s.replaceAll('+',' '));}catch{throw bad('invalid parameter encoding');}};
  const key=decode(split<0?pair:pair.slice(0,split)),value=decode(split<0?'':pair.slice(split+1));
  const match=/^([^\[\]]+)((?:\[[^\[\]]*\])*)$/.exec(key);
  if(!match)throw bad('invalid parameter key');
  const parts=[match[1],...Array.from(match[2].matchAll(/\[([^\]]*)\]/g),m=>m[1])];
  if(parts.length>16||parts.some(unsafe))throw bad('invalid parameter nesting');
  let target=out;
  for(let i=0;i<parts.length;i++){
   const part=parts[i],last=i===parts.length-1;
   if(part===''){
    if(!last||!Array.isArray(target))throw bad('unsupported parameter array');
    target.push(value);break;
   }
   if(Array.isArray(target))throw bad('conflicting parameter types');
   if(last){
    if(Object.hasOwn(target,part)&&typeof target[part]!=='string')throw bad('conflicting parameter types');
    target[part]=value;
   }else{
    const array=parts[i+1]==='';
    if(!Object.hasOwn(target,part))target[part]=array?[]:object();
    if(target[part]===null||typeof target[part]!=='object'||Array.isArray(target[part])!==array)throw bad('conflicting parameter types');
    target=target[part];
   }
  }
 }
 return out;
}
export function queryParams(request){return formParams(new URL(request.url).search.slice(1));}
export async function bodyParams(request){
 const type=(request.headers.get('content-type')??'').split(';',1)[0].trim().toLowerCase();
 const json=type==='application/json'||/^application\/[^;]+\+json$/.test(type);
 const form=type==='application/x-www-form-urlencoded';
 const multipart=type==='multipart/form-data';
 if(!json&&!form&&!multipart)return object();
 const reader=request.body?.getReader();
 if(!reader)return object();
 let size=0;const chunks=[];
 try{
  for(;;){const {done,value}=await reader.read();if(done)break;size+=value.length;if(size>MAX_BODY_BYTES){await reader.cancel();throw Object.assign(Error(`request body exceeds ${MAX_BODY_BYTES} bytes`),{status:413});}chunks.push(value);}
 }finally{reader.releaseLock();}
 const bytes=new Uint8Array(size);let offset=0;for(const chunk of chunks){bytes.set(chunk,offset);offset+=chunk.length;}
 if(multipart){
  let data;
  try{data=await new Response(bytes,{headers:{'content-type':request.headers.get('content-type')}}).formData();}
  catch{throw bad('invalid multipart form data');}
  const fields=new URLSearchParams();
  for(const [key,value] of data){
   if(typeof value!=='string')throw Object.assign(Error('file form fields are not supported'),{status:415});
   fields.append(key,value);
  }
  return formParams(fields.toString());
 }
 let text;try{text=new TextDecoder('utf-8',{fatal:true}).decode(bytes);}catch{throw bad('invalid body UTF-8');}
 if(!text)return object();
 if(form)return formParams(text);
 let data;try{data=JSON.parse(text);}catch{throw bad('invalid JSON');}
 // Keep params a Hash even for a top-level JSON array/scalar.
 return data!==null&&typeof data==='object'&&!Array.isArray(data)?data:{_json:data};
}
