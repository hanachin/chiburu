import {callCaptured} from './bridge.mjs';
import {instantiate} from './vm/d25b922b5b7b857b.mjs';
import {encode, decode} from './vm/ef111cc2c6b78ed0.mjs';

function equal(actual, expected, label) {
  if (JSON.stringify(actual) !== JSON.stringify(expected))
    throw Error(label + ': ' + JSON.stringify(actual) + ' expected ' + JSON.stringify(expected));
}
const sequences = [
  ['open', 'put:1', 'invoke:0', 'get:1'],
  ['open', 'put:1', 'invoke:0', 'get:1', 'put:1', 'invoke:1', 'invoke:0', 'get:1'],
  ['open', 'put:2', 'put:3', 'invoke:0', 'invoke:1', 'invoke:0', 'get:2', 'get:3'],
  []
];
const fmt = e => (e.op === 'open' ? e.op : e.op + ':' + (e.slot ?? e.site));
const enc = new TextEncoder(), dec = new TextDecoder();
const services = {stdio: {read() {throw Error('unexpected read');}, write() {throw Error('unexpected write');}}};
export async function verify(caller, full, planText, contract, tests) {
  const plan = JSON.parse(planText);
  const digest = new DataView(await crypto.subtle.digest('SHA-256', enc.encode(planText)));
  const token = [0,4,8,12].map(i => digest.getUint32(i));
  const fields = WebAssembly.Module.imports(caller).map(x => [x.module, x.name, x.kind]);
  equal(fields, ['open','put','invoke','get'].map(name => ['vm',name,'function']), 'caller imports');
  const operation = contract.operations[0];
  const examples = [], summaries = [];
  for (const test of tests) {
    const {entry, args} = test;
    const method = plan.methods[entry];
    const trace = [];
    let loads = 0;
    const result = await callCaptured(caller, plan, token, entry, args, async () => {
      loads++;
      return (await instantiate(full, {services})).instance;
    }, e => trace.push(e));
    equal(loads, entry === 3 ? 0 : 1, 'provider loads');
    equal(result.map(String), test.result, 'CRuby method');
    equal(trace.map(fmt), sequences[entry], 'ABI trace');
    const transfers = trace.filter(e => e.slot !== undefined);
    equal(transfers.map(e => [e.op,e.slot]), method.transfers, 'compiler vs actual ABI');
    equal(transfers.reduce((s,e) => s + e.bytes,0), [16,32,32,0][entry], 'Ruby value bytes');
    const ignored = entry === 2 ? 1 : 2;
    equal(transfers.filter(e => e.slot === ignored).length, 0, 'uncaptured local transfers');
    const path = '/' + method.entry.split('#')[1];
    const rackFields = Object.entries({PATH_INFO:path,A:args[0],B:args[1],C:args[2]??0})
      .map(([name,v]) => ({name,value:enc.encode(String(v))}));
    const oracle = await instantiate(full, {services});
    const request = encode(operation.params.request, {fields:rackFields,body:new Uint8Array()});
    const bytes = await oracle.binding.callBytes(request);
    const reply = decode(operation.result.args[0], bytes);
    equal(reply.status, test.status, 'Rack status');
    equal(Object.fromEntries(reply.headers.map(h=>[h.name,dec.decode(h.value)])), test.headers, 'Rack headers');
    equal(dec.decode(reply.body), test.body, 'CRuby vs full VM Rack body');
    equal(result.join(','), dec.decode(reply.body), 'resumed AOT vs full VM');
    summaries.push(trace);
    if (!examples[entry]) examples[entry] = {entry:method.entry,args,result:result.map(String),trace};
  }
  equal(summaries[0], summaries[1], 'changing i changes no VM argument or result');
  // Hold a request at its first VM call. Another call completes before it resumes.
  let release, signal;
  const gate = new Promise(r => {release = r;});
  const ready = new Promise(r => {signal = r;});
  const instance = async () => (await instantiate(full, {services})).instance;
  const pending = callCaptured(caller, plan, token, 0, [85,4], async () => {signal(); await gate; return instance();});
  await ready;
  const other = await callCaptured(caller, plan, token, 0, [-4,12], instance);
  release();
  equal([other.map(String),(await pending).map(String)], [['-3','19'],['86','11']], 'isolated requests');
  let rejected = false;
  try {await callCaptured(caller,plan,token.map(n=>n^1),0,[1,2],instance);}
  catch (error) {rejected = error.message === 'provider plan mismatch';}
  equal(rejected,true,'foreign plan rejection');
  return {cases: tests.length, separateMemories:true, interleavedRequests:true, foreignPlanRejected:true, examples};
}
