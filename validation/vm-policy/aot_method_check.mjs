export async function checkAotMethods({manifest, primary, full, instantiate, instantiateFull, cases}) {
  function same(actual, expected, label) {
    if (JSON.stringify(actual) !== JSON.stringify(expected)) {
      throw Error(label + " expected " + JSON.stringify(expected) + " got " + JSON.stringify(actual));
    }
  }
  same(manifest.execution_backend, "aot-with-vm", "backend");
  same(manifest.aot_string_method_abi, 2, "AOT method ABI");
  const methods = new Map(manifest.aot_string_methods.map(method => [method.irep, method]));
  let loads = 0, callbacks = [];
  const app = await instantiate(primary, {
    async loadProvider(owner) {
      loads++;
      const {instance} = await instantiateFull(full, {
        expectedDigest: manifest.prepared_sha256,
        sharedOwner: {...owner, __chiburu_aot_string_method(id, length, data, argument) {
          const result = owner.__chiburu_aot_string_method(id, length, data, argument);
          const method = methods.get(id);
          const entry = [method.selector, length, result];
          if (method.arity === 1) {
            if (data <= 0 || data + length > owner.memory.buffer.byteLength) throw Error("AOT slice is outside shared memory");
            entry.push(String(argument));
          }
          callbacks.push(entry);
          return result;
        }},
        services: {stdio: {
          read() { throw Error("unexpected stdin read"); },
          write() { throw Error("unexpected stdout write"); },
        }},
      });
      same(instance.exports.memory === owner.memory, true, "shared memory");
      return instance;
    },
  });
  same(loads, 0, "startup VM loads");
  const rows = [];
  for (const {selector, text, expected, vmLoads, calls} of cases) {
    callbacks = [];
    const before = loads;
    let result;
    try {
      const response = await app.call({PATH_INFO: text, HTTP_X_METHOD: selector});
      same(response.status, 200, selector + " HTTP status");
      result = new TextDecoder().decode(response.body);
    } catch (error) {
      if (error.message !== "uncaught Guest exception at typed entry") throw error;
      result = null;
    }
    same(result, expected, selector + " body");
    same(loads - before, vmLoads, selector + " VM loads");
    same(callbacks, calls, selector + " AOT calls");
    rows.push({selector, result, vmLoads, callbacks});
  }
  const direct = await instantiate(primary, {loadFullVM: () => full});
  const parallelInputs = [["to_s", "first"], ["dump", "second#{value}"]];
  const parallel = await Promise.all(parallelInputs.map(async ([selector, text]) => {
    const response = await direct.call({PATH_INFO: text, HTTP_X_METHOD: selector});
    same(response.status, 200, "default provider status");
    return new TextDecoder().decode(response.body);
  }));
  same(parallel, ["first", '"second\\#{value}"'], "default provider parallel responses");
  const byte = manifest.aot_string_methods.find(method => method.selector === "getbyte");
  same(byte?.arity, 1, "getbyte arity");
  const raw = await WebAssembly.instantiate(primary, {dynamic: {
    call_encoded() { throw Error("unexpected VM call"); },
  }});
  const {alloc_input, memory, __chiburu_aot_string_method: getByte} = raw.exports;
  const data = alloc_input(3);
  new Uint8Array(memory.buffer, data, 3).set([0, 255, 65]);
  const indexes = [[0n, [2, 0]], [1n, [2, 255]], [-1n, [2, 65]], [-3n, [2, 0]],
    [3n, [4, 0]], [-4n, [4, 0]], [(1n << 60n) - 1n, [4, 0]], [-(1n << 60n), [4, 0]]];
  for (const [index, expected] of indexes) {
    same(getByte(byte.irep, 3, data, index), expected, "byte index " + index);
  }
  same(getByte(byte.irep, 0, data, 0n), [4, 0], "empty byte slice");
  same(getByte(byte.irep, 3, memory.buffer.byteLength - 2, 0n), [0, 0], "invalid byte slice");
  return rows;
}
