import {startRequest} from './shared-runtime.mjs';
import {encode, decode} from './vm/ef111cc2c6b78ed0.mjs';

const page = 65536;
function check(ok, message) { if (!ok) throw Error(message); }
function equal(actual, expected, message) {
  check(JSON.stringify(actual) === JSON.stringify(expected), message + ': ' + JSON.stringify(actual));
}
function mark(memory, seed) {
  const low = new Uint8Array(memory.buffer, 0, page);
  for (let i = 0; i < page; i++) low[i] = 1 + ((i * 13 + (i >>> 8) + seed) % 255);
  return low.slice();
}
function preserved(memory, expected) {
  const actual = new Uint8Array(memory.buffer, 0, page);
  const different = actual.findIndex((value,i) => value !== expected[i]);
  check(different === -1, 'AOT page changed at ' + different);
}
// The four fixture methods and Rack entry perform no host I/O.
function fixtureImports(module) {
  const result = {};
  for (const {module: ns, name, kind} of WebAssembly.Module.imports(module)) {
    if (ns === 'env' && name === 'memory' && kind === 'memory') continue;
    check(kind === 'function', 'unexpected VM import ' + name);
    (result[ns] ??= {})[name] = () => {throw Error('unexpected fixture host call ' + name);};
  }
  return result;
}

async function runChecked(request, methods, test, seed) {
  const expected = mark(request.memory, seed);
  const view = new DataView(expected.buffer);
  test.args.forEach((v,i) => view.setInt32(16+i*4,v,true));
  test.result.forEach((v,i) => view.setBigInt64(256+i*8,BigInt(v),true));
  equal(await request.run(test.entry, methods[test.entry], test.args), test.result, 'CRuby result');
  preserved(request.memory, expected);
}

async function rackComparison(caller, load, contract, method, test, seed) {
  const memory = new WebAssembly.Memory({initial:1, maximum:1024});
  const expected = mark(memory,seed);
  const {attachProvider} = await import('./shared-provider.mjs');
  const vm = await attachProvider(caller,memory,load,fixtureImports);
  preserved(memory,expected);
  const op = contract.operations[0], enc = new TextEncoder(), dec = new TextDecoder();
  const fields = Object.entries({PATH_INFO:'/'+method.entry.split('#')[1],
    A:test.args[0], B:test.args[1], C:test.args[2]??0}).map(([name,value])=>({name,value:enc.encode(String(value))}));
  const bytes = encode(op.params.request,{fields,body:new Uint8Array()});
  const ptr = vm.alloc_input(bytes.length);
  check(ptr >= page,'Rack input overlaps AOT');
  new Uint8Array(memory.buffer,ptr,bytes.length).set(bytes);
  const [status,address,length] = vm.wit_call(ptr,bytes.length);
  check(status === 0 && address >= page,'Rack call did not return VM data');
  const reply = decode(op.result.args[0],new Uint8Array(memory.buffer,address,length));
  equal([reply.status, Object.fromEntries(reply.headers.map(h=>[h.name,dec.decode(h.value)])), dec.decode(reply.body)],
        [test.status,test.headers,test.body], 'relocated Rack result');
  preserved(memory,expected);
}

export async function verifyShared(caller, loadModule, layout, plan, contract, cases) {
  equal(WebAssembly.Module.imports(caller).map(i=>i.name),['open','invoke'],'caller imports');
  const fastId = plan.methods.findIndex(m => m.entry === 'CaptureProbe#local');
  check(fastId >= 0,'missing Ruby AOT-only method');
  const fast = cases.filter(t=>t.entry === fastId), slow = cases.filter(t=>t.entry !== fastId);
  let loads = 0, peak = 0, rackCases = 0;
  const load = () => {loads++; return loadModule();};
  for (const [i,test] of [...fast,...slow].entries()) {
    const req = await startRequest(caller,load,fixtureImports);
    check(req.memory.buffer.byteLength === page,'eager memory allocation');
    const before = loads;
    await runChecked(req,plan.methods,test,i);
    const usesVM = test.entry !== fastId;
    equal(loads-before,Number(usesVM),'deferred loads');
    const size = req.memory.buffer.byteLength;
    check(usesVM ? size >= layout.vm_pages*page : size === page,'unexpected request size');
    peak = Math.max(peak,size);
  }
  const methodLoads = loads;
  for (const [i,test] of cases.entries()) {
    await rackComparison(caller,loadModule,contract,plan.methods[test.entry],test,i);
    rackCases++;
  }
  const mixed = await startRequest(caller,load,fixtureImports);
  for (const i of [fast[0],slow[0],slow[1],slow.at(-1),fast[1]]) await runChecked(mixed,plan.methods,i,129);
  equal(loads-methodLoads,1,'provider reused in one request');

  let entered, resume;
  const waiting = new Promise(r=>{entered=r;});
  const gate = new Promise(r=>{resume=r;});
  const first = await startRequest(caller,async () => {entered(); await gate; return loadModule();},fixtureImports);
  const pending = runChecked(first,plan.methods,slow[0],3);
  await waiting;
  check(first.memory.buffer.byteLength === page,'memory grew before deferred module arrived');
  const other = await startRequest(caller,loadModule,fixtureImports);
  await runChecked(other,plan.methods,slow[1],37);
  check(other.memory !== first.memory, 'memory shared across requests');
  resume();
  await pending;

  const {attachProvider} = await import('./shared-provider.mjs');
  const exhausted = new WebAssembly.Memory({initial:1,maximum:1});
  const bytes = mark(exhausted,92);
  let denied = false;
  try { await attachProvider(caller,exhausted,loadModule,fixtureImports); }
  catch (e) { denied = e instanceof RangeError; }
  check(denied,'missing growth failure');
  preserved(exhausted,bytes);
  for (const [bad,label] of [[async () => {throw Error('load');},'load failure'],[async () => caller,'foreign provider']]) {
    const req = await startRequest(caller,bad,fixtureImports);
    let rejected = false;
    try { await req.run(slow[0].entry,plan.methods[slow[0].entry],slow[0].args); } catch {rejected = true;}
    check(rejected && req.memory.buffer.byteLength === page,label+' grew memory or resumed');
  }
  return {cases:cases.length, aotOnly:fast.length, aotOnlyLoads:0, vmCases:slow.length, vmLoads:methodLoads, rackCases,
    initialBytes:page, aotOnlyFinalBytes:page, bytesAtFirstAttach:layout.vm_pages*page,
    maxObservedMethodBytes:peak, firstPageCheckedBytes:page, reusedProvider:true, independentRequests:true,
    failedLoadsAndGrowthChecked:true};
}
