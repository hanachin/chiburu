import fs from 'node:fs';
const [wasm, bytecode] = process.argv.slice(2);
const {instance} = await WebAssembly.instantiate(fs.readFileSync(wasm), {tiny_host: {call() {throw Error('unexpected host call');}}});
const e=instance.exports;e.host_reset();const hash=name=>{let h=2166136261;for(const c of Buffer.from(name))h=Math.imul(h^c,16777619)>>>0;return h};const host=e.host_define_module(hash('Host'),0);if(host===0||e.host_define_singleton_method(host,hash('read'),1)!==1||e.host_define_singleton_method(host,hash('write'),2)!==1||e.host_define_singleton_method(host,hash('delete'),3)!==1)throw Error('Host registration failed');
const bytes=fs.readFileSync(bytecode);new Uint8Array(e.memory.buffer).set(bytes,e.program_ptr());
const result=e.run(bytes.length);
if(result<-(1n<<62n))throw Error('VM error '+result);
const output=e.stdout_len?Buffer.from(new Uint8Array(e.memory.buffer,e.stdout_ptr(),e.stdout_len())).toString():'';
console.log(JSON.stringify({result:String(result),output}));
