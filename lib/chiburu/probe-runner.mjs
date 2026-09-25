import {timeHost} from '../../time-host.mjs';
import fs from 'node:fs';import {Worker,isMainThread,parentPort,workerData} from 'node:worker_threads';
if(isMainThread){
 const [wasm,manifest]=process.argv.slice(2),module=await WebAssembly.compile(fs.readFileSync(wasm)),rows=JSON.parse(fs.readFileSync(manifest));
 for(const row of rows){
  const result=await new Promise(resolve=>{const worker=new Worker(new URL(import.meta.url),{workerData:{module,mrb:fs.readFileSync(row.bytecode)}});let finished=false;const done=value=>{if(finished)return;finished=true;clearTimeout(timer);worker.terminate();resolve(value);};const timer=setTimeout(()=>done({status:'timeout'}),2000);worker.on('message',done);worker.on('error',e=>done({status:'vm_error',detail:e.message}));worker.on('exit',code=>{if(!finished)done({status:'vm_error',detail:'worker exit '+code});});});
  Object.assign(row,result);
 }
 fs.writeFileSync(manifest,JSON.stringify(rows));
}else{
 try{
  const instance=await WebAssembly.instantiate(workerData.module,{chiburu_time:timeHost,tiny_host:{call(){throw Error('unexpected host call');}}}),e=instance.exports;
  new Uint8Array(e.memory.buffer).set(workerData.mrb,e.program_ptr());const result=e.run(workerData.mrb.length);
  const output=e.stdout_len?Buffer.from(new Uint8Array(e.memory.buffer,e.stdout_ptr(),e.stdout_len())).toString():'';
  if(output.split('\n').includes('CHIBURU_PROBE_SKIP')){parentPort.postMessage({status:'vm_skipped',detail:output.slice(-500)});}
  else if(result<-(1n<<62n)){const message=e.error_message_len?Buffer.from(new Uint8Array(e.memory.buffer,e.error_message_ptr(),e.error_message_len())).toString():'';parentPort.postMessage({status:message==='assertion failed'?'assertion_failed':'vm_error',detail:'VM '+String(result+(1n<<63n))+': '+message,array_objects:e.array_objects_used?.(),array_elements:e.array_elems_used?.()});}
  else parentPort.postMessage({status:output.split('\n').includes('CHIBURU_PROBE_PASS')?'passed':'assertion_not_completed',detail:output.slice(-500)});
 }catch(e){parentPort.postMessage({status:'vm_error',detail:e.message});}
}
