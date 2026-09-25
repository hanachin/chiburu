import fs from 'node:fs';
import {pathToFileURL} from 'node:url';
import {fileURLToPath} from 'node:url';
import { Worker, isMainThread, workerData, parentPort } from 'node:worker_threads';
if (isMainThread) {
  const [wasm, bytecode, output, timeout, root=fileURLToPath(new URL('../../../',import.meta.url))] = process.argv.slice(2);
  const worker = new Worker(new URL(import.meta.url), {workerData: {wasm, bytecode, output, root}});
  let done = false;
  const finish = async result => {
    if (done) return;
    done = true;
    clearTimeout(timer);
    await worker.terminate();
    console.log(JSON.stringify(result));
  };
  const timer = setTimeout(() => finish({captured: false, reason: 'initialization exceeded capture time limit'}), Number(timeout));
  worker.on('message', finish);
  worker.on('error', error => { clearTimeout(timer); console.error(error); process.exitCode = 1; });
} else {
  const {wasm, bytecode, output, root} = workerData;
  const {hostValue,hostFrame}=await import(pathToFileURL(root+'/worker-runtime.mjs'));
  const {dynamicRegexpHost}=await import(pathToFileURL(root+'/regexp-dynamic-host.mjs'));
  const plan=root+'/.build/regexp-plan.json';
  const regexp=dynamicRegexpHost(fs.existsSync(plan)?JSON.parse(fs.readFileSync(plan,'utf8')):[]);
  const decoder=new TextDecoder('utf-8',{fatal:true});
  const fields = [];
  let hostCalled = false;
  const {instance} = await WebAssembly.instantiate(fs.readFileSync(wasm), {
    neck_diag: {field: (kind, index, key, value) => fields.push([kind,index,key,BigInt.asUintN(64,value).toString()])},
    tiny_host: {call(id,argc,args,kwc) {
      const view=new DataView(e.memory.buffer),values=[];
      for(let i=0;i<argc;i++)values.push(hostValue(e,view.getBigUint64(args+8*i,true)));
      const resource=values[0] instanceof Uint8Array?decoder.decode(values[0]):'';
      if(id!==1||kwc!==0||argc!==2||!Array.isArray(values[1])||!['regexp://pattern','regexp://match','regexp://match/data'].includes(resource)){
        hostCalled=true;throw Error('host call before focus');
      }
      const result=resource==='regexp://pattern'?regexp.pattern(...values[1]):resource==='regexp://match'?regexp.test(...values[1]):regexp(...values[1]);
      const frame=hostFrame(result);
      if(e.host_reply_set_len(frame.byteLength)!==1)throw Error('Regexp reply exceeds capacity');
      new Uint8Array(e.memory.buffer).set(frame,e.host_reply_ptr());return -3n;
    }}
  });
  const e = instance.exports;
  e.host_reset();
  const hash = name => { let h = 2166136261; for (const c of Buffer.from(name)) h = Math.imul(h ^ c, 16777619) >>> 0; return h; };
  const host = e.host_define_module(hash('Host'), 0);
  if (host === 0 || e.host_define_singleton_method(host, hash('read'), 1) !== 1 || e.host_define_singleton_method(host, hash('write'), 2) !== 1 || e.host_define_singleton_method(host, hash('delete'), 3) !== 1) throw Error('Host registration failed');
  const bytes = fs.readFileSync(bytecode);
  new Uint8Array(e.memory.buffer).set(bytes, e.program_ptr());
  try {
    const result = e.run(bytes.length);
    if (result !== 0n || fields.filter(f => f[0] === 0 && f[2] === 0).length !== 1) {
      parentPort.postMessage({captured: false, reason: `unsupported state or focus not reached (VM result ${result})`});
    } else if (e.stdout_len?.() > 0) {
      parentPort.postMessage({captured: false, reason: 'output before focus must remain observable'});
    } else {
      fs.writeFileSync(output, JSON.stringify({format: 1, fields, regexp:regexp.entries}, null, 2) + '\n');
      parentPort.postMessage({captured: true});
    }
  } catch (error) {
    if (!hostCalled && !(error instanceof WebAssembly.RuntimeError)) throw error;
    parentPort.postMessage({captured: false, reason: hostCalled ? 'host call before focus' : 'initialization trapped'});
  }
}
