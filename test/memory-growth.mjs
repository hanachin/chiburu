import assert from 'node:assert/strict';
import fs from 'node:fs';
import {runVm} from '../worker-runtime.mjs';
import {timeHost} from '../time-host.mjs';
const [name,wasm,mrb]=process.argv.slice(2);
// Lower the engine maximum while leaving the allocator's compiled limit intact.
// This exercises an actual failing memory.grow instruction.
function engineLimit(bytes,pages){
  let at=8;const chunks=[bytes.subarray(0,8)];
  const read=()=>{let n=0,shift=0,b;do{b=bytes[at++];n+=(b&127)*2**shift;shift+=7;}while(b&128);return n;};
  const leb=n=>{const out=[];do{const b=n&127;n=Math.floor(n/128);out.push(b|(n?128:0));}while(n);return out;};
  while(at<bytes.length){const start=at,id=bytes[at++],size=read(),end=at+size;if(id===5){assert.equal(read(),1);assert.equal(read(),1);const min=read();read();assert.ok(min<=pages);const data=Buffer.from([1,1,...leb(min),...leb(pages)]);chunks.push(Buffer.from([5,...leb(data.length)]),data);}else chunks.push(bytes.subarray(start,end));at=end;}
  return Buffer.concat(chunks);
}
const bytes=fs.readFileSync(wasm);
const module=new WebAssembly.Module(name==='grow_failure'?engineLimit(bytes,16):bytes);
const program=fs.readFileSync(mrb);
if(name==='host'){
  let output,reads=0;
  runVm(module,program,(operation,url,value)=>{if(operation==='read')return reads++===0?{text:'猫'.repeat(30_000),items:Array.from({length:70_000},(_,i)=>i)}:'z'.repeat(2_000_000);output=value;return null;});
  // Host strings are byte arrays in the write ABI.
  assert.equal(new TextDecoder().decode(output),'猫'.repeat(30_000)+'!');
  console.log(JSON.stringify({passed:true}));
}else{
  const e=new WebAssembly.Instance(module,{chiburu_time:timeHost,tiny_host:{call(){throw Error('unexpected Host call');}}}).exports;
  const initial=e.memory.buffer.byteLength;
  new Uint8Array(e.memory.buffer).set(program,e.program_ptr());
  const start=performance.now();let result,error;
  try{result=e.run(program.length);}catch(caught){error=caught;}
  if(['oom','pool_oom','grow_failure','fixed'].includes(name)){
    assert.ok(error instanceof WebAssembly.RuntimeError || result<-(1n<<62n));
    assert.ok(e.memory.buffer.byteLength<=1_048_576);
    if(name==='fixed')assert.equal(e.memory_grow_count(),0);
    if(name==='pool_oom'&&error)assert.equal(e.memory_failed(),1);
  }else{
    if(error)throw error;
    assert.ok(result>=-(1n<<62n),`VM error ${result+(1n<<63n)}`);
    if(['small','unbounded','comparison'].includes(name)){
      assert.equal(result,42n);
      if(name==='comparison')assert.ok(e.memory.buffer.byteLength<=1_048_576);
      else assert.equal(e.memory_grow_count(),0);
    }
    else if(name==='reuse'){
      const peak=e.memory.buffer.byteLength;assert.equal(e.result_len(),100_000);
      e.run(program.length);assert.equal(e.result_len(),100_000);assert.equal(e.memory.buffer.byteLength,peak);assert.equal(e.memory_grow_count(),0);
    }
    else{
      assert.match(new TextDecoder().decode(new Uint8Array(e.memory.buffer,e.stdout_ptr(),e.stdout_len())),/CHIBURU_PROBE_PASS/);
      assert.ok(e.memory_grow_count()>0);
    }
  }
  console.log(JSON.stringify({passed:true,initial_bytes:initial,final_bytes:e.memory.buffer.byteLength,grows:e.memory_grow_count(),elapsed_ms:performance.now()-start}));
}
