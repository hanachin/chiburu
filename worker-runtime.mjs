import {timeHost} from './time-host.mjs';
import {openServices} from './services.mjs';
import {bodyParams} from './params-host.mjs';

const encoder=new TextEncoder();
const strictDecoder=new TextDecoder('utf-8',{fatal:true});
const HOST_READ=1,HOST_WRITE=2,HOST_DELETE=3;

function bytes(value){
 if(value instanceof Uint8Array)return value;
 if(value instanceof ArrayBuffer)return new Uint8Array(value);
 if(ArrayBuffer.isView(value))return new Uint8Array(value.buffer,value.byteOffset,value.byteLength);
 throw Error('binary value required');
}
function sameBytes(left,right){
 if(left.byteLength!==right.byteLength)return false;
 for(let i=0;i<left.byteLength;i++)if(left[i]!==right[i])return false;
 return true;
}
function concat(chunks){
 const size=chunks.reduce((sum,chunk)=>sum+chunk.byteLength,0),out=new Uint8Array(size);
 let offset=0;for(const chunk of chunks){out.set(chunk,offset);offset+=chunk.byteLength;}return out;
}
function scalar(size,write){const out=new Uint8Array(size);write(new DataView(out.buffer));return out;}
const tag=value=>Uint8Array.of(value);
const u32=value=>scalar(4,view=>view.setUint32(0,value,true));
const i64=value=>scalar(8,view=>view.setBigInt64(0,BigInt(value),true));
const f64=value=>scalar(8,view=>view.setFloat64(0,value,true));

export function hostValue(exports,value,seen=new Set()){
 value=BigInt.asUintN(64,value);
 if(value===0n)return null;
 if(value===2n)return false;
 if(value===6n)return true;
 if((value&7n)===1n){
  const number=Number(BigInt.asIntN(64,value)>>3n);
  if(!Number.isSafeInteger(number))throw Error('integer exceeds host precision');
  return number;
 }
 if((value&7n)===5n){
  const length=exports.host_string_len(value),out=new Uint8Array(length);
  for(let i=0;i<length;i++)out[i]=exports.host_string_byte(value,i);
  return out;
 }
 if((value&7n)===7n||(value&7n)===2n){
  if(seen.has(value))throw Error('cyclic host argument');
  seen.add(value);
  const length=exports.host_collection_len(value),array=(value&7n)===7n;
  const out=array?[]:Object.create(null);
  for(let i=0;i<length;i++){
   const item=hostValue(exports,exports.host_collection_get(value,i,0),seen);
   if(array)out.push(item);
   else {
    const rawKey=exports.host_collection_get(value,i,1);
    let key;
    if(exports.host_is_symbol?.(rawKey)){
     const length=exports.host_symbol_len(rawKey),data=new Uint8Array(length);
     for(let j=0;j<length;j++)data[j]=exports.host_symbol_byte(rawKey,j);
     key=data;
    } else key=hostValue(exports,rawKey,seen);
    if(!(key instanceof Uint8Array))throw Error('host Hash keys must be Strings');
    out[strictDecoder.decode(key)]=item;
   }
  }
  seen.delete(value);
  return out;
 }
 if(exports.host_is_float?.(value)){
  const number=exports.host_float_value(value);
  if(!Number.isFinite(number))throw Error('non-finite host number');
  return number;
 }
 throw Error('unsupported host Value');
}

export function hostFrame(root){
 const chunks=[],seen=new Set();
 const write=(value,depth)=>{
  if(depth>32)throw Error('host value nesting exceeds 32');
  if(value===null||value===undefined){chunks.push(tag(0));return;}
  if(value===false){chunks.push(tag(1));return;}
  if(value===true){chunks.push(tag(2));return;}
  if(typeof value==='number'){
   if(Number.isSafeInteger(value)&&value>=-(2**60)&&value<2**60){chunks.push(tag(3),i64(value));return;}
   if(!Number.isFinite(value))throw Error('non-finite host number');
   chunks.push(tag(4),f64(value));return;
  }
  if(typeof value==='string'||value instanceof Uint8Array||value instanceof ArrayBuffer||ArrayBuffer.isView(value)){
   const data=typeof value==='string'?encoder.encode(value):bytes(value);
   chunks.push(tag(5),u32(data.byteLength),data);return;
  }
  if(typeof value!=='object')throw Error('unsupported host reply value');
  if(seen.has(value))throw Error('cyclic host reply');
  seen.add(value);
  if(Array.isArray(value)){
   chunks.push(tag(6),u32(value.length));
   for(const item of value)write(item,depth+1);
  } else {
   const entries=Object.entries(value);
   chunks.push(tag(7),u32(entries.length));
   for(const [key,item] of entries){
    const data=encoder.encode(key);chunks.push(u32(data.byteLength),data);write(item,depth+1);
   }
  }
  seen.delete(value);
 };
 write(root,0);
 return concat(chunks);
}

function fnv(name){let hash=2166136261;for(const byte of encoder.encode(name))hash=Math.imul(hash^byte,16777619)>>>0;return hash;}
function errorMessage(exports){return exports.error_message_len?strictDecoder.decode(new Uint8Array(exports.memory.buffer,exports.error_message_ptr(),exports.error_message_len())):'';}
function hostError(exports,error){
 const message=encoder.encode(Array.from(String(error?.message??error)).slice(0,200).join(''));
 if(exports.host_reply_set_len(message.byteLength)!==1)throw Error('host error too long');
 new Uint8Array(exports.memory.buffer).set(message,exports.host_reply_ptr());
}

function vmSetup(module,bytecode,handler,{asyncHost=false}={}){
 if(!(module instanceof WebAssembly.Module))throw new TypeError('WebAssembly.Module required');
 const program=bytes(bytecode),original=program.slice();
 let exports,lastHostError=null;
 const operation=id=>id===HOST_READ?'read':id===HOST_WRITE?'write':'delete';
 const reply=result=>{
  if(result===null||result===undefined)return 0n;
  if(result===false)return 2n;
  if(result===true)return 6n;
  if(typeof result==='number'){
   if(!Number.isSafeInteger(result)||Math.abs(result)>=2**60)throw Error('unsupported numeric reply');
   return BigInt(result)*8n+1n;
  }
  if(typeof result==='string'||result instanceof Uint8Array||result instanceof ArrayBuffer||ArrayBuffer.isView(result)){
   const data=typeof result==='string'?encoder.encode(result):bytes(result);
   if(exports.host_reply_set_len(data.byteLength)!==1)throw Error('host String exceeds reply buffer');
   new Uint8Array(exports.memory.buffer).set(data,exports.host_reply_ptr());
   return -1n;
  }
  const frame=hostFrame(result);
  if(exports.host_reply_set_len(frame.byteLength)!==1)throw Error('host value exceeds VM reply buffer');
  new Uint8Array(exports.memory.buffer).set(frame,exports.host_reply_ptr());
  return -3n;
 };
 const invoke=(id,argc,args,kwc)=>{
  if(![HOST_READ,HOST_WRITE,HOST_DELETE].includes(id)||kwc!==0)throw Error('bad host call');
  const view=new DataView(exports.memory.buffer),values=[];
  for(let i=0;i<argc;i++)values.push(hostValue(exports,view.getBigUint64(args+8*i,true)));
  return handler(operation(id),...values);
 };
 const failCall=error=>{
  lastHostError={status:Number(error?.status)||500,message:Array.from(String(error?.message??error)).slice(0,200).join('')};
  hostError(exports,lastHostError);
  return -2n;
 };
 const call=asyncHost?new WebAssembly.Suspending(async(id,argc,args,kwc)=>{
  try{return reply(await invoke(id,argc,args,kwc));}catch(error){return failCall(error);}
 }):((id,argc,args,kwc)=>{
  try{
   const result=invoke(id,argc,args,kwc);
   if(result&&typeof result.then==='function')throw Error('asynchronous Host resource requires runVmAsync');
   return reply(result);
  }catch(error){return failCall(error);}
 });
 const imports={
  chiburu_time:timeHost,
  tiny_host:{call}
 };
 const instance=new WebAssembly.Instance(module,imports);exports=instance.exports;
 exports.host_reset();
 const host=exports.host_define_module(fnv('Host'),0);
 if(host===0)throw Error('Host module registration failed');
 if(exports.host_define_singleton_method(host,fnv('read'),HOST_READ)!==1||exports.host_define_singleton_method(host,fnv('write'),HOST_WRITE)!==1||exports.host_define_singleton_method(host,fnv('delete'),HOST_DELETE)!==1)throw Error('Host method registration failed');
 new Uint8Array(exports.memory.buffer).set(program,exports.program_ptr());
 const run=asyncHost?WebAssembly.promising(exports.run):exports.run;
 return {exports,program,original,lastHostError:()=>lastHostError,run};
}

function finishVm(state,result){
 const {exports,program,original}=state;
 if(result<-(1n<<62n)){
  const rubyMessage=errorMessage(exports),error=Error('VM '+String(result+(1n<<63n))+': '+rubyMessage),lastHostError=state.lastHostError();
  error.rubyMessage=rubyMessage;
  if(lastHostError&&rubyMessage===lastHostError.message)error.status=lastHostError.status;
  throw error;
 }
 const finalProgram=new Uint8Array(exports.memory.buffer,exports.program_ptr(),program.byteLength);
 if(!sameBytes(finalProgram,original))throw Error('bytecode mutated');
 return result;
}

export function runVm(module,bytecode,handler){
 const state=vmSetup(module,bytecode,handler);
 let result;
 try{result=state.run(state.program.byteLength);}
 catch(error){if(state.exports.memory_failed?.())throw Error('VM memory limit exceeded');throw error;}
 return finishVm(state,result);
}

export async function runVmAsync(module,bytecode,handler){
 if(typeof WebAssembly.Suspending!=='function'||typeof WebAssembly.promising!=='function')throw Error('JSPI is required for asynchronous Host resources');
 const state=vmSetup(module,bytecode,handler,{asyncHost:true});
 let result;
 try{result=await state.run(state.program.byteLength);}
 catch(error){if(state.exports.memory_failed?.())throw Error('VM memory limit exceeded');throw error;}
 return finishVm(state,result);
}

function failureResponse(error,log){
 const status=Number(error?.status)||500;
 if(status>=500&&!error?.status)(log??console.error)(error?.stack??error);
 return new Response((error?.status?String(error.message):'Application failed')+'\n',{status,headers:{'content-type':'text/plain; charset=utf-8'}});
}

export function createWorkerHandler(module,bytecode,{log,regexpMatch,routeMatch,backends}={}){
 const program=bytes(bytecode).slice();
 const asyncHost=Object.values(backends??{}).some(backend=>Object.values(backend).some(fn=>fn?.constructor?.name==='AsyncFunction'));
 return function fetch(request,env,ctx){
  try{
   if(!(request instanceof Request))throw Object.assign(Error('Request required'),{status:400});
   const execute=parsed=>{
   const services=openServices({env,ctx,regexpMatch,routeMatch,backends}),context=services.forRequest(request,parsed);
   const finish=()=>{
    const response=context.result();
    if(!(response instanceof Response))throw Error('Ruby did not return a response');
    return response;
   };
   if(asyncHost)return runVmAsync(module,program,context.call).then(finish);
   runVm(module,program,context.call);
   return finish();
   };
   if(request.body)return bodyParams(request).then(execute).catch(error=>failureResponse(error,log));
   const result=execute({});
   return result&&typeof result.then==='function'?result.catch(error=>failureResponse(error,log)):result;
  }catch(error){return failureResponse(error,log);}
 };
}
