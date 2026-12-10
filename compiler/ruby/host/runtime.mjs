import {contract as original} from './generated/binding.mjs';
import {contract as bulk} from './generated/regexp-bulk-binding.mjs';
import {bind} from './binding.mjs';
const contract={...original,operations:[...original.operations,...bulk.operations]};
const bindHost=(module,services,options)=>bind(contract,module,services,options);
export async function instantiate(module,{services={},databases={},asyncHost=false}={}){
  if(!(module instanceof WebAssembly.Module))module=await WebAssembly.compile(module);
  const required=new Set(WebAssembly.Module.imports(module).map(imp=>{
    const op=contract.operations.find(o=>o.module===imp.module&&o.name===imp.name);
    if(!op)throw Error('Host ABI mismatch');return op.interface;
  }));
  const selected={...services};
  for(const name of required){
    if(selected[name])continue;
    if(['regexp','regexp-bulk','json','d1'].includes(name)){
      const load=async()=>{
        if(name==='regexp-bulk')return (await import('./regexp-bulk-service.mjs')).createRegexpBulkService();
        if(name==='regexp')return (await import('./regexp-service.mjs')).createRegexpService();
        if(name==='json')return (await import('./json-service.mjs')).createJSONService();
        return (await import('./d1-service.mjs')).createD1Service(databases);
      };
      if(asyncHost){
        // An over-retained Wasm import need not eagerly load its JS service.
        // Promise handlers use the same checked JSPI result path as custom services.
        let pending;
        selected[name]=Object.fromEntries(contract.operations.filter(op=>op.interface===name).map(op=>
          [op.name,(...args)=>(pending??=load()).then(service=>service[op.name](...args))]));
      }else selected[name]=await load();
    }
    else if(name==='clock')selected.clock={now:()=>({ok:BigInt(Date.now())})};
    else if(name==='time'){
      const t=await import('../chiburu/time-host.mjs');
      selected.time={now:t.timeNow,'local-epoch':t.timeLocalEpoch,'local-offset':t.timeLocalOffset,'local-dst':t.timeLocalDst};
    }else throw Error('Host service required: '+name);
  }
  const binding=bindHost(module,selected,{asyncHost});
  const instance=await WebAssembly.instantiate(module,binding.imports);binding.attach(instance);
  return {binding,instance,interfaces:[...required].sort()};
}
