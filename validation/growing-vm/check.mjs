import {encode,decode as unpack} from './release/vm/ef111cc2c6b78ed0.mjs';
const page = 65536;
const decode = new TextDecoder();
const equal = (a,b,why) => { if(JSON.stringify(a)!==JSON.stringify(b))throw Error(why+': '+JSON.stringify(a)); };
function check(ok, why) { if(!ok)throw Error(why); }
const sha = async bytes => Array.from(new Uint8Array(await crypto.subtle.digest('SHA-256',bytes)),v=>v.toString(16).padStart(2,'0')).join('');
const pattern = (n,seed=0) => Uint8Array.from({length:n},(_,i)=>97+(i*17+(i>>>8)+seed)%26);
const quiet = {stdio:{read(){throw Error('unexpected read');},write(b){return {ok:b.length};}}};

export async function verify({main, full, arrayAot, arrayVM, instantiate, instantiateFull, cases, contract}) {
  const traces = [];
  for (const c of cases.rack) {
    const path = pattern(c.n);
    let owner, vm, base = 0, calls = 0, prefixAtAttach;
    const stages = [], events = [];
    const services = {stdio:{read:quiet.stdio.read,write(b) { events.push(decode.decode(b)); return {ok:b.length}; }}};
    const options = {services, loadProvider: async primary => {
      check(!owner,'repeated provider initialization');
      owner = primary;
      stages.push(owner.memory.buffer.byteLength);
      prefixAtAttach = new Uint8Array(owner.memory.buffer).slice(0,owner.alloc_input(0));
      vm = (await instantiateFull(full,{sharedOwner:owner,services})).instance.exports;
      check(vm.memory === owner.memory,'different memory instances');
      const live = new Uint8Array(owner.memory.buffer);
      check(prefixAtAttach.every((v,i)=>live[i]===v),'image overwrote live input');
      base = vm.__chiburu_image_base.value;
      check(base>=prefixAtAttach.length && base%page===0,'overlapping image');
      stages.push(owner.memory.buffer.byteLength);
      return {memory:vm.memory,__chiburu_image_base:vm.__chiburu_image_base,
        alloc_input:vm.alloc_input,__chiburu_provider_token:vm.__chiburu_provider_token,
        dynamic_invoke_encoded(...args) {
          calls++;
          const result=vm.dynamic_invoke_encoded(...args);
          stages.push(owner.memory.buffer.byteLength);
          return result;
        }};
    }};
    for (const mode of ['default','observed']) {
      events.length=0;
      let loads=0;
      const app=await instantiate(main, mode==='default'?{services,loadFullVM:()=>{loads++;return full;}}:options);
      const reply=await app.call({PATH_INFO:path,HTTP_X_FIRST:c.op,HTTP_X_SECOND:c.op}).catch(e=>{throw Error(JSON.stringify({n:c.n,op:c.op,mode,loads,calls,events,stages})+' '+e.message);});
      equal([reply.status,reply.headers,reply.body.length,await sha(reply.body)], [c.status,c.headers,c.size,c.sha256], 'CRuby Rack '+c.n);
      equal(events,['prefix','suffix'],'request replay');
      if(mode==='default') equal(loads,Number(c.op!=='upcase'),'default lazy loading');
    }
    if(owner) {
      stages.push(owner.memory.buffer.byteLength);
      equal(calls,2,'dynamic calls');
      if(c.n>=65535) {
        check(stages[0]>page, 'request did not grow before VM');
        check(stages.at(-1)>stages.at(-2),'AOT did not grow after the VM returned');
      }
      traces.push({n:c.n,base,bytes:stages});
    } else equal(c.op,'upcase','missing observed VM');
  }

  const ownerFor = async () => (await WebAssembly.instantiate(main,{host:{write:()=>0},dynamic:{
    call_encoded:()=>{throw Error('unexpected dynamic call from allocator');}
  }})).exports;
  // Enter the full Rack VM with a nonzero base and exercise guest -> Host::Stdio.
  const hostOwner = await ownerFor();
  const guardPtr=hostOwner.alloc_input(131103), guardBytes=pattern(131103,7);
  new Uint8Array(hostOwner.memory.buffer,guardPtr,guardBytes.length).set(guardBytes);
  const writes=[];
  const bound = await instantiateFull(full,{sharedOwner:hostOwner,services:{stdio:{read:quiet.stdio.read,
    write(b){writes.push(decode.decode(b));return {ok:b.length};}}}});
  const op=contract.operations[0];
  const encoder=new TextEncoder();
  const fields=Object.entries({PATH_INFO:'abc',HTTP_X_FIRST:'to_s',HTTP_X_SECOND:'to_s'})
    .map(([name,v])=>({name,value:encoder.encode(v)}));
  const reply=unpack(op.result.args[0],await bound.binding.callBytes(encode(op.params.request,{fields,body:new Uint8Array()})));
  equal([reply.status, decode.decode(reply.body), writes],[201,'<abc|!abc?>',['prefix','suffix']],'relocated Host byte buffers');
  const live = new Uint8Array(hostOwner.memory.buffer,guardPtr,guardBytes.length);
  check(guardBytes.every((b,i)=>live[i]===b),'Host overwrote older allocation');
  const cursor=hostOwner.alloc_input(0), size=hostOwner.memory.buffer.byteLength;
  let denied=false;
  try{ await instantiateFull(full,{sharedOwner:hostOwner,expectedDigest:'ff'.repeat(32),services:quiet}); }
  catch(e){denied=e.message==='VM image identity mismatch';}
  check(denied && hostOwner.alloc_input(0)===cursor && hostOwner.memory.buffer.byteLength===size,'foreign image changed memory');
  denied=false;
  try{hostOwner.alloc_input(64*1024*1024);}catch(e){denied=e instanceof WebAssembly.RuntimeError;}
  check(denied && hostOwner.alloc_input(0)===cursor && hostOwner.memory.buffer.byteLength===size,'over-limit allocation changed heap');

  const startArray = async pad => {
    const owner = await ownerFor();
    const p=owner.alloc_input(pad), expected=pattern(pad,11);
    new Uint8Array(owner.memory.buffer,p,pad).set(expected);
    const vm=(await instantiateFull(arrayVM,{sharedOwner:owner,services:quiet})).instance.exports;
    const base=vm.__chiburu_image_base;
    check(vm.memory===owner.memory && base.value>=p+pad,'array heap overlaps AOT');
    const aot=(await WebAssembly.instantiate(arrayAot,{request:{memory:owner.memory},image:{base,invoke:vm.alias_invoke}})).exports;
    return {owner, vm, aot, guard() {
      const view=new Uint8Array(owner.memory.buffer,p,pad);
      check(expected.every((n,i)=>n===view[i]),'old AOT allocation changed');
    }};
  };
  const runs=[];
  for (const pad of [0,65537,148123,1048579]) {
    const {owner,vm,aot,guard}=await startArray(pad);
    let stable, lastPayload, moved=0;
    for (const [index,n] of cases.values.entries()) {
      const [field,closed]=aot.exercise(n);
      if(stable===undefined) stable=field;
      check(field===stable && closed===stable,'array aliases or identity changed');
      equal(aot.length(field),index+1,'AOT array length');
      const payload=aot.payload(field);
      if(lastPayload!==undefined && lastPayload!==payload)moved++;
      lastPayload=payload;
      if(index%15===0) {
        const one=owner.alloc_input(page+index+1);
        const two=vm.__chiburu_image_base.value + vm.alloc_input(page+index+1);
        check(two>=one+page+index+1,'overlapping allocators');
        new Uint8Array(owner.memory.buffer,one,page+index+1).fill(0xc3);
        new Uint8Array(owner.memory.buffer,two,page+index+1).fill(0x3c);
      }
      for(let j=0;j<=index;j++) {
        const v=BigInt(cases.expected[j]);
        check(aot.at(field,j)===v && aot.at(closed,j)===v,'stale array data');
      }
    }
    check(moved>0,'array backing store did not relocate');
    guard();
    runs.push({pad,appends:cases.values.length,payloadMoves:moved,base:vm.__chiburu_image_base.value});
  }
  const [a,b]=await Promise.all([startArray(10),startArray(10)]);
  const [x]=a.aot.exercise(12),[y]=b.aot.exercise(89);
  equal([Number(a.aot.at(x,0)),Number(b.aot.at(y,0))],[12,89],'request isolation');
  return {rackInputs:cases.rack.length,defaultAndObserved:cases.rack.length*2,rubyArrayRuns:runs,growth:traces,isolated:true,hostBuffers:true,failedReservationPreserved:true};
}
