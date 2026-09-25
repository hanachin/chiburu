export const MAX_RESPONSE_BYTES=8_388_608;
const encoder=new TextEncoder();
const strictDecoder=new TextDecoder('utf-8',{fatal:true});
const invalid=message=>Object.assign(Error(message),{status:500});
const headerName=/^[!#$%&'*+\-.^_`|~0-9a-z]+$/;
function bytes(value){
 if(value instanceof Uint8Array)return value;
 if(value instanceof ArrayBuffer)return new Uint8Array(value);
 if(ArrayBuffer.isView(value))return new Uint8Array(value.buffer,value.byteOffset,value.byteLength);
 return null;
}
const string=value=>{
 if(typeof value==='string')return value;
 const data=bytes(value);if(data){try{return strictDecoder.decode(data);}catch{throw invalid('Rack String must be valid UTF-8');}}
 throw invalid('Rack String required');
};
const join=chunks=>{const size=chunks.reduce((sum,chunk)=>sum+chunk.byteLength,0),out=new Uint8Array(size);let offset=0;for(const chunk of chunks){out.set(chunk,offset);offset+=chunk.byteLength;}return out;};
export function rackEnvironment(request){
 const url=new URL(request.url);try{decodeURIComponent(url.pathname);}catch{throw Object.assign(Error('invalid URL encoding'),{status:400});}
 const scheme=url.protocol.slice(0,-1),port=url.port||(scheme==='https'?'443':'80');
 const env={REQUEST_METHOD:request.method,SCRIPT_NAME:'',PATH_INFO:url.pathname||'/',QUERY_STRING:url.search.slice(1),SERVER_NAME:url.hostname||'localhost',SERVER_PORT:port,SERVER_PROTOCOL:request.cf?.httpProtocol??'HTTP/1.1','rack.url_scheme':scheme};
 for(const [name,value] of request.headers){
  const key=['content-type','content-length'].includes(name)?name.toUpperCase().replaceAll('-','_'):'HTTP_'+name.toUpperCase().replaceAll('-','_');
  env[key]=value;
 }
 return env;
}
export function rackResponse(status,source,method){
 if(!Number.isInteger(status)||status<200||status>599)throw invalid('supported Rack status range is 200..599');
 if(source===null||typeof source!=='object'||Array.isArray(source)||bytes(source))throw invalid('Rack headers must be a Hash');
 const headers=new Headers(),empty=status===204||status===304;
 for(const [name,value] of Object.entries(source)){
  if(name==='status'||name.startsWith('rack.')||/[A-Z]/.test(name)||!headerName.test(name))throw invalid('invalid Rack response header');
  const convert=value=>{const out=string(value);if(/[\0\r\n]/.test(out))throw invalid('invalid Rack header value');return out;};
  if(Array.isArray(value)){for(const item of value)headers.append(name,convert(item));}else headers.set(name,convert(value));
  if(empty&&['content-type','content-length'].includes(name))throw invalid('header forbidden for empty response');
 }
 const length=headers.get('content-length');
 if(length!==null&&!/^\d+$/.test(length))throw invalid('invalid content-length');
 const chunks=[];let size=0;
 return {
  push(value){const data=typeof value==='string'?encoder.encode(value):bytes(value);if(!data)throw invalid('Rack body chunks must be Strings');size+=data.byteLength;if(size>MAX_RESPONSE_BYTES)throw invalid(`response exceeds ${MAX_RESPONSE_BYTES} bytes`);if(empty&&data.byteLength)throw invalid('body forbidden for empty response');chunks.push(data);},
  finish(){if(method!=='HEAD'&&length!==null&&Number(length)!==size)throw invalid('content-length mismatch');const body=method==='HEAD'||empty?null:join(chunks);return new Response(body,{status,headers});}
 };
}
