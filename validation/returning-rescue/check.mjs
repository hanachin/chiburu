const decode = new TextDecoder();
function requireEqual(actual, expected, message) {
  if (JSON.stringify(actual) !== JSON.stringify(expected)) {
    throw Error(message + ": " + JSON.stringify({actual, expected}));
  }
}

export async function verify({instantiate, instantiateFull, primary, full, cases}) {
  const results = await Promise.all(cases.map(async row => {
    const writes = [];
    const services = {
      stdio: {
        read() { throw Error("unexpected read"); },
        write(bytes) { writes.push(decode.decode(bytes)); return {ok: bytes.length}; },
      },
    };
    let loads = 0, mutations = 0, sends = 0, pagesAdded = 0;
    const app = await instantiate(primary, {
      services,
      async loadProvider(owner) {
        loads++;
        const vm = (await instantiateFull(full, {sharedOwner: owner, services, asyncHost: false})).instance.exports;
        requireEqual(vm.memory === owner.memory, true, "shared request memory");
        function grow() {
          const before = owner.memory.buffer.byteLength;
          owner.alloc_input(4 * 65536);
          const added = (owner.memory.buffer.byteLength - before) / 65536;
          if (added <= 0) throw Error("memory did not grow");
          pagesAdded += added;
        }
        return {
          ...vm,
          returning_array_call(...args) { mutations++; return vm.returning_array_call(...args); },
          dynamic_invoke_encoded(...args) {
            sends++;
            const outcome = vm.dynamic_invoke_encoded(...args);
            grow();
            return outcome;
          },
        };
      },
    });
    requireEqual(loads, 0, "startup VM loads");
    let reply;
    try {
      const response = await app.call(row.env);
      reply = {status: response.status, headers: response.headers, body: decode.decode(response.body)};
    } catch (error) {
      if (error.message !== "uncaught Guest exception at typed entry") throw error;
      reply = {error: true};
    }
    requireEqual(reply, row.outcome.error ? {error: true} : row.outcome, "HTTP or uncaught error");
    requireEqual(writes, row.writes, "ordered Host effects");
    requireEqual(loads, 1, "request VM loads");
    requireEqual(mutations, row.writes.includes("rescue") ? 2 : 1, "array mutation count");
    requireEqual(sends, row.env.HTTP_X_METHOD === "upcase" ? 0 : 1, "VM String call count");
    return {selector: row.env.HTTP_X_METHOD ?? null, sends, mutations, writes, pagesAdded};
  }));

  const traps = [];
  const trapped = await instantiate(primary, {
    services: {stdio: {write(bytes) { traps.push(decode.decode(bytes)); return {ok: bytes.length}; }}},
    async loadProvider(owner) {
      const vm = (await instantiateFull(full, {sharedOwner: owner, asyncHost: false,
        services: {stdio: {read: () => ({ok: new Uint8Array()}), write: b => ({ok: b.length})}}})).instance.exports;
      return {...vm, dynamic_invoke_encoded() { throw new WebAssembly.RuntimeError("test VM trap"); }};
    },
  });
  let trap;
  try { await trapped.call(cases[0].env); } catch (error) { trap = error; }
  requireEqual(trap instanceof WebAssembly.RuntimeError, true, "trap must reach the caller");
  requireEqual(traps, ["before"], "trap must not enter Ruby rescue");
  return {requests: results.length, rescued: results.filter(row => row.writes.includes("rescue")).length,
    growth: results.reduce((total, row) => total + row.pagesAdded, 0), traps: 1, rows: results};
}
