import {encode,decode} from './codec.mjs';
import {textStorage} from './text-storage.mjs';
import {inlineTree} from '../../../runtime/host/json/value-tree.mjs';
const text=new TextEncoder();
// Only a packaged application owns an immutable operation catalog. Its
// cache holds descriptors and immutable module literals. Request services,
// handles and linear memory always belong to the individual binding.
function link(contract,module,image){
  const all=WebAssembly.Module.imports(module);
  const text=all.some(i=>i.module==='chiburu:text/v2');
  const selected=all.filter(i=>i.module!=='chiburu:text/v2' && !(image && i.module==='chiburu:image/v1'));
  const operations=selected.map(imp=>{
    const op=contract.operations.find(o=>o.module===imp.module&&o.name===imp.name);
    if(!op||imp.kind!=='function')throw Error('Host ABI mismatch: '+imp.module+'.'+imp.name);
    // A record's wire order is the argument order.
    const params=op.result.kind==='result' ? {kind:'tuple',args:Object.values(op.params)} : null;
    const jsonTree=op.interface==='json' && op.name==='generate-value';
    return {op,params,jsonTree};
  });
  return {text,selected,operations,literals:text && contract.links && new Map()};
}
export function bind(contract,module,services,{asyncHost=false,image}={}){
  let instance,used=false,pending=false;
  const base=image?.base??0;
  const imports=image?{'chiburu:image/v1':image.imports}:{};
  const cache=!image && contract.links;
  let plan=cache && cache.get(module);
  if(!plan){
    plan=link(contract,module,image);
    if(cache)cache.set(module,plan);
  }
  let storage;
  if(plan.text){
    storage=textStorage(()=>instance.exports.memory,base,plan.literals);
    imports['chiburu:text/v2']=storage.imports;
  }
  const allocate=bytes=>{
    if(bytes.length>1048576)throw Error('WIT output limit');
    const ptr=instance.exports.alloc_input(bytes.length)>>>0;
    if(base+ptr+bytes.length>instance.exports.memory.buffer.byteLength)throw Error('WIT allocation bounds');
    new Uint8Array(instance.exports.memory.buffer).set(bytes,base+ptr);
    return [ptr,bytes.length];
  };
  for(const {op,params,jsonTree} of plan.operations){
    const handler=services[op.interface]?.[op.name];if(typeof handler!=='function')throw Error('missing Host operation '+op.interface+'.'+op.name);
    let invoke;
    if(!params){
      invoke=(...values)=>{
        const result=handler(...values);
        if(typeof result!=='number'||!Number.isFinite(result))throw Error('native scalar Host result');
        if(op.result.kind==='s32'&&(!Number.isInteger(result)||result < -2147483648||result > 2147483647))throw Error('native scalar Host range');
        return result;
      };
    }else{
      const failure=op.result.args[1]?.kind==='record' && op.result.args[1];
      const fail=error=>{
        if(failure)throw error;
        return [1,...allocate(text.encode(String(error?.message??error)))];
      };
      invoke=(ptr,length)=>{
        if(!instance||pending)throw Error('Host reentry');
        try{
          const acceptReferences=storage && length<0;
          if(acceptReferences)length=~length;
          if(ptr<0||length<0||length>1048576||base+ptr+length>instance.exports.memory.buffer.byteLength)throw Error('WIT input bounds');
          // Only the packaged serializer finishes reading before allocation or
          // suspension. inlineTree needs an owned copy because it rewrites IDs.
          const borrow=jsonTree && handler===contract.generateJSON &&
            (!storage || (acceptReferences && !!handler.withTextStorage));
          const args=decode(params,new Uint8Array(instance.exports.memory.buffer,base+ptr,length),storage,borrow);
          const finish=result=>{
            if(!result||Object.keys(result).length!==1)throw Error('WIT result');
            if(Object.hasOwn(result,'err')){
              if(failure)return [1,...allocate(encode(failure,result.err))];
              if(typeof result.err!=='string')throw Error('WIT error string');
              return fail(result.err);
            }
            if(!Object.hasOwn(result,'ok'))throw Error('WIT result tag');
            return [0,...allocate(encode(op.result.args[0],result.ok,acceptReferences ? storage : undefined))];
          };
          // A tree is a list<u8> at the public WIT boundary. Only opt-in
          // handlers see its internal string references.
          const useStorage=acceptReferences && handler.withTextStorage;
          if(storage && !useStorage && jsonTree){
            inlineTree(args[0],storage);
          }
          const result=useStorage ? handler.withTextStorage(storage,...args) : handler(...args);
          if(result&&typeof result.then==='function'){
            if(!asyncHost){Promise.resolve(result).catch(()=>{});throw Error('JSPI required');}
            pending=true;return Promise.resolve(result).then(finish).catch(fail).finally(()=>{pending=false;});
          }
          return finish(result);
        }catch(error){return fail(error);}
      };
      if(asyncHost){if(typeof WebAssembly.Suspending!=='function')throw Error('JSPI unavailable');invoke=new WebAssembly.Suspending(invoke);}
    }
    (imports[op.module]??={})[op.name]=invoke;
  }
  async function enter(bytes,httpType){
    if(!instance||used)throw Error('one request per instance');used=true;
    if(httpType)storage.enableResponse();
    const [ptr,length]=allocate(bytes);
    const fn=asyncHost?WebAssembly.promising(instance.exports.wit_call):instance.exports.wit_call;
    const [status,p,n]=await fn(ptr,length);
    if(status!==0)throw Error('uncaught Guest exception at typed entry');
    if(!Number.isInteger(p)||!Number.isInteger(n)||p<0||n<0||n>1048576||base+p+n>instance.exports.memory.buffer.byteLength)throw Error('WIT entry output bounds');
    const frame=new Uint8Array(instance.exports.memory.buffer,base+p,n);
    if(!httpType)return frame.slice();
    // Decode the final frame in place. The codec owns the remaining byte
    // fields and the returned body never borrows the instance's memory.
    const response=decode(httpType,frame);
    response.body=storage.responseBody(response.body,p+n,n);
    return response;
  }
  return {
    imports,selected:plan.selected,
    encodeRack(type,request,names){return encode(type,request,undefined,storage,names);},
    attach(value){if(instance)throw Error('already attached');instance=value;},
    callBytes:bytes=>enter(bytes),
    callHttp:(bytes,type)=>enter(bytes,type),
  };
}
