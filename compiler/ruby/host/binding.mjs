import {encode,decode} from './codec.mjs';
import {textStorage} from './text-storage.mjs';
const text=new TextEncoder();
export function bind(contract,module,services,{asyncHost=false,image}={}){
  let instance,used=false,pending=false;
  const base=image?.base??0;
  const imports=image?{'chiburu:image/v1':image.imports}:{};
  const all=WebAssembly.Module.imports(module);
  let storage;
  if(all.some(i=>i.module==='chiburu:text/v1')){
    storage=textStorage(()=>instance.exports.memory,base);
    imports['chiburu:text/v1']=storage.imports;
  }
  const selected=all.filter(i=>i.module!=='chiburu:text/v1' && !(image && i.module==='chiburu:image/v1'));
  const allocate=bytes=>{
    if(bytes.length>1048576)throw Error('WIT output limit');
    const ptr=instance.exports.alloc_input(bytes.length)>>>0;
    if(base+ptr+bytes.length>instance.exports.memory.buffer.byteLength)throw Error('WIT allocation bounds');
    new Uint8Array(instance.exports.memory.buffer).set(bytes,base+ptr);
    return [ptr,bytes.length];
  };
  for(const imp of selected){
    const op=contract.operations.find(o=>o.module===imp.module&&o.name===imp.name);
    if(!op||imp.kind!=='function')throw Error('Host ABI mismatch: '+imp.module+'.'+imp.name);
    const handler=services[op.interface]?.[op.name];if(typeof handler!=='function')throw Error('missing Host operation '+op.interface+'.'+op.name);
    let invoke;
    if(op.result.kind!=='result'){
      invoke=(...values)=>{
        const result=handler(...values);
        if(typeof result!=='number'||!Number.isFinite(result))throw Error('native scalar Host result');
        if(op.result.kind==='s32'&&(!Number.isInteger(result)||result < -2147483648||result > 2147483647))throw Error('native scalar Host range');
        return result;
      };
    }else{
      const params={kind:'record',fields:op.params};
      const fail=error=>[1,...allocate(text.encode(String(error?.message??error)))];
      invoke=(ptr,length)=>{
        if(!instance||pending)throw Error('Host reentry');
        try{
          const acceptReferences=storage && length<0;
          if(acceptReferences)length=~length;
          if(ptr<0||length<0||length>1048576||base+ptr+length>instance.exports.memory.buffer.byteLength)throw Error('WIT input bounds');
          // decode owns list<u8> results before a handler can grow memory or suspend.
          const input=decode(params,new Uint8Array(instance.exports.memory.buffer,base+ptr,length),storage);
          const finish=result=>{
            if(!result||Object.keys(result).length!==1)throw Error('WIT result');
            if(Object.hasOwn(result,'err')){if(typeof result.err!=='string')throw Error('WIT error string');return fail(result.err);}
            if(!Object.hasOwn(result,'ok'))throw Error('WIT result tag');
            return [0,...allocate(encode(op.result.args[0],result.ok,acceptReferences ? storage : undefined))];
          };
          const result=handler(...Object.values(input));
          if(result&&typeof result.then==='function'){
            if(!asyncHost){Promise.resolve(result).catch(()=>{});throw Error('JSPI required');}
            pending=true;return Promise.resolve(result).then(finish).catch(fail).finally(()=>{pending=false;});
          }
          return finish(result);
        }catch(error){return fail(error);}
      };
      if(asyncHost){if(typeof WebAssembly.Suspending!=='function')throw Error('JSPI unavailable');invoke=new WebAssembly.Suspending(invoke);}
    }
    (imports[imp.module]??={})[imp.name]=invoke;
  }
  return {imports,selected,encodeRack(type,request){return encode(type,request,undefined,storage);},attach(value){if(instance)throw Error('already attached');instance=value;},async callBytes(bytes){
    if(!instance||used)throw Error('one request per instance');used=true;
    const [ptr,length]=allocate(bytes);
    const fn=asyncHost?WebAssembly.promising(instance.exports.wit_call):instance.exports.wit_call;
    const [status,p,n]=await fn(ptr,length);
    if(status!==0)throw Error('uncaught Guest exception at typed entry');
    if(!Number.isInteger(p)||!Number.isInteger(n)||p<0||n<0||n>1048576||base+p+n>instance.exports.memory.buffer.byteLength)throw Error('WIT entry output bounds');
    return new Uint8Array(instance.exports.memory.buffer).slice(base+p,base+p+n);
  }};
}
