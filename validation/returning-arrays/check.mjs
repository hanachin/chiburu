const decoder = new TextDecoder();
const unexpected = () => { throw new Error("unexpected Host::Stdio call"); };
const services = {stdio: {read: unexpected, write: unexpected}};
function check(condition, message) {
  if (!condition) throw new Error(message);
}

export async function verify({name, cases, instantiate, instantiateFull, primary, full}) {
  function compare(reply, expected) {
    check(reply.status === expected.status, name + " status");
    check(decoder.decode(reply.body) === expected.body, name + " body: " + decoder.decode(reply.body));
    check(Object.keys(reply.headers).length === Object.keys(expected.headers).length, name + " headers");
  }

  let loads = 0;
  const app = await instantiate(primary, {loadFullVM: async () => { loads++; return full; }});
  check(loads === 0, "VM loaded during startup");
  const replies = await Promise.all(cases.map(c => app.call(c.env)));
  replies.forEach((reply, i) => compare(reply, cases[i]));
  check(loads === cases.length, "expected one VM instance per request");

  const handles = new Set();
  let opened = 0, mutations = 0, pagesAdded = 0;
  const instrumented = await instantiate(primary, {loadProvider: async owner => {
    const vm = (await instantiateFull(full, {sharedOwner: owner, services})).instance.exports;
    check(vm.memory === owner.memory, "separate memory");
    function grow() {
      const before = owner.memory.buffer.byteLength;
      owner.alloc_input(3 * 65536);
      const added = (owner.memory.buffer.byteLength - before) / 65536;
      check(added > 0, "expected memory.grow");
      pagesAdded += added;
    }
    return {...vm,
      returning_array_new(site, count) {
        const result = vm.returning_array_new(site, count);
        grow();
        opened++;
        handles.add(result[0]);
        return result;
      },
      returning_array_call(site, ref, arg) {
        check(handles.has(ref), "unregistered VM array reference");
        const result = vm.returning_array_call(site, ref, arg);
        grow();
        mutations++;
        return result;
      },
    };
  }});
  compare(await instrumented.call(cases[0].env), cases[0]);
  check(opened === (name === "app" ? 1 : 2) && opened === handles.size, "array identity or duplicate promotion");
  check(mutations === (name === "app" ? 6 : 3), "mutation count");
  for (const fault of ["foreign-memory", "identity", "vm-status"]) {
    let injected = false;
    const broken = await instantiate(primary, {loadProvider: async owner => {
      const vm = (await instantiateFull(full, {sharedOwner: owner, services})).instance.exports;
      injected = true;
      if (fault === "foreign-memory") return {...vm, memory: new WebAssembly.Memory({initial: 1})};
      if (fault === "identity") return {...vm, __chiburu_provider_token: () => []};
      return {...vm, returning_array_call: () => [1, 0n]};
    }});
    let rejected = false;
    try { await broken.call(cases[0].env); } catch { rejected = true; }
    check(injected && rejected, fault + " was accepted");
  }
  return {name, requests: cases.length, opened, mutations, pagesAdded, faults: 3};
}

export async function verifyEntryFallback({instantiate, primary, release}) {
  check(release.execution_backend === "full-vm" && release.entry_fallback === true, "entry VM not selected");
  check(release.request_replay === false, "request replay");
  const effects = [];
  const app = await instantiate(primary, {services: {stdio: {
    read: unexpected,
    write(bytes) {
      effects.push(decoder.decode(bytes));
      return {ok: bytes.length};
    },
  }}});
  check(effects.length === 0, "Host effects during startup");
  const rows = [];
  for (const [selector, body] of [["upcase", "/ADA!/captured//Ada"], ["reverse", "!adA//captured//Ada"]]) {
    effects.length = 0;
    const response = await app.call({PATH_INFO: "/Ada", HTTP_X_METHOD: selector});
    check(response.status === 200 && decoder.decode(response.body) === body, "incorrect VM response");
    check(effects.length === 2 && effects[0] === "before" && effects[1] === "after", "Host effect count or order");
    rows.push({selector, body, effects: effects.slice()});
  }
  return rows;
}
