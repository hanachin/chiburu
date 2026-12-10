// The oracle enters the full VM through wit_call from a fresh instance.
// The application under test enters the AOT module and uses the real operation provider.
const encoder = new TextEncoder();
const decoder = new TextDecoder();
const bytes = value => typeof value === "string" ? encoder.encode(value) : value;

function equal(actual, expected, label) {
  if (JSON.stringify(actual) !== JSON.stringify(expected)) {
    throw Error(label + ": " + JSON.stringify({actual, expected}));
  }
}

function request(path, first, second) {
  const fields = Object.entries({PATH_INFO:path, HTTP_X_FIRST:first, HTTP_X_SECOND:second})
    .filter(([, value]) => value !== undefined);
  const parts = [];
  function word(n) {
    const data = new Uint8Array(4);
    new DataView(data.buffer).setUint32(0, n, true);
    parts.push(data);
  }
  function chunk(value) {
    const data = bytes(value);
    word(data.length);
    parts.push(data);
  }
  word(fields.length);
  for (const [key, value] of fields) { chunk(key); chunk(value); }
  chunk("");
  const result = new Uint8Array(parts.reduce((s, p) => s + p.length, 0));
  let at = 0;
  for (const part of parts) { result.set(part, at); at += part.length; }
  return result;
}

function options(events, failWrite) {
  return {services:{stdio:{read() { throw Error("unexpected read"); }, write(value) {
    const message = decoder.decode(value);
    events.push(message);
    if (message === failWrite) return {err:"write failed"};
    return {ok:value.length};
  }}}};
}

async function observe(call) {
  try { return {bytes:Array.from(await call())}; }
  catch (error) { return {error:error instanceof WebAssembly.RuntimeError ? "trap" : "exception"}; }
}

export async function verify(main, full, instantiate, instantiateFull) {
  const cases = [
    ["fast", "/abc", "upcase", "upcase", 0],
    ["one", "/abc", "reverse", "upcase", 1],
    ["second", "/abc", "upcase", "reverse", 1],
    ["two", "/abc", "reverse", "reverse", 1],
    ["utf8", "/沖縄", "reverse", "reverse", 1],
    ["binary", new Uint8Array([255,0,97]), "reverse", "reverse", 1],
    ["empty", "", "reverse", "reverse", 1],
    ["binary squeeze", new Uint8Array([255,255]), "squeeze", "to_s", 1],
    ["non-string", "/x", "bytesize", "reverse", 1],
    ["non-string second", "/x", "reverse", "bytesize", 1],
    ["unknown first", "/x", "unknown_method", "reverse", 1],
    ["unknown second", "/x", "reverse", "unknown_method", 1],
    ["missing first", "/x", undefined, "reverse", 1],
    ["missing second", "/x", "reverse", undefined, 1],
    ["write failure before", "/x", "reverse", "reverse", 0, "prefix"],
    ["write failure after", "/x", "reverse", "reverse", 1, "suffix"],
  ];
  for (const [name, path, first, second, loads, fail] of cases) {
    const data = request(path, first, second);
    const writes = [], referenceWrites = [];
    let count = 0;
    const app = await instantiate(main, {...options(writes, fail), loadFullVM:() => { count++; return full; }});
    const vm = await instantiateFull(full, options(referenceWrites, fail));
    const expected = await observe(() => vm.binding.callBytes(data));
    const actual = await observe(() => app.callBytes(data));
    equal(actual, expected, name + " response");
    equal(writes, referenceWrites, name + " writes");
    equal(count, loads, name + " loads");
    if (name === "missing first" || name === "missing second") {
      equal(actual, {error:"exception"}, "missing selector returns a Ruby exception");
      equal(writes, ["prefix"], "missing selector stops before suffix");
    }
    if (name === "binary squeeze") {
      equal(actual.bytes.slice(-5), [60, 33, 255, 63, 62], "preserve the remaining FF byte");
    }
    if (name === "two") {
      if (!actual.bytes || !decoder.decode(Uint8Array.from(actual.bytes)).endsWith("</abc?!>")) throw Error("unexpected response body");
      equal(writes, ["prefix", "suffix"], name);
    }
  }
  const writes = [];
  let begin, finish;
  const started = new Promise(resolve => {begin = resolve;});
  const gate = new Promise(resolve => {finish = resolve;});
  const blocked = await instantiate(main, {...options(writes), async loadFullVM() {
    writes.push("load"); begin(); await gate; return full;
  }});
  const data = request("/abc", "reverse", "reverse");
  const pending = blocked.callBytes(data);
  await started;
  equal(writes, ["prefix","load"], "suspended");
  const otherWrites = [];
  const other = await instantiate(main, {...options(otherWrites), loadFullVM:() => full});
  await other.callBytes(data);
  equal(otherWrites, ["prefix","suffix"], "concurrent independent request");
  equal(writes, ["prefix","load"], "isolated writes");
  finish();
  await pending;
  equal(writes, ["prefix","load","suffix"], "resumed once");
  const calls = [];
  const countedWrites = [];
  const services = options(countedWrites);
  const counted = await instantiate(main, {...services, async loadProvider() {
    const native = (await instantiateFull(full, services)).instance.exports;
    return {...native,
      dynamic_invoke_encoded(site, ...args) {
        calls.push(site);
        return native.dynamic_invoke_encoded(site, ...args);
      },
      wit_call(...args) { calls.push("Rack entry"); return native.wit_call(...args); },
    };
  }});
  await counted.callBytes(data);
  equal(calls, [2, 4], "real operation calls");
  equal(countedWrites, ["prefix", "suffix"], "real operation writes");
  const probe = (await instantiateFull(full, options([]))).instance.exports;
  const p = probe.alloc_input(1);
  new Uint8Array(probe.memory.buffer)[p] = 120;
  const missingStatus = probe.dynamic_invoke_encoded(2, p, 1, 0, 0, 0, 0);
  equal(missingStatus, [1, 0, 0, 0], "nil selector returns the guest exception status");
  const failures = [];
  const broken = await instantiate(main, {...options(failures), loadFullVM:() => {failures.push("load"); throw Error("read failed");}});
  equal(await observe(() => broken.callBytes(data)), {error:"exception"}, "load failure");
  equal(failures, ["prefix","load"], "no replay after load failure");
  return {full_vm_comparisons:cases.length, real_operation_sites:calls, missing_selector_status:missingStatus[0], suspension:true, concurrent_request:true, load_failure:true};
}
