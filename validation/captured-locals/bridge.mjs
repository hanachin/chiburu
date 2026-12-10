// Each invocation owns its caller memory and VM context. Only put/get carry Ruby values.
export async function callCaptured(callerModule, plan, token, entry, args, loadVM, observe = () => {}) {
  const method = plan.methods[entry];
  if (!method || args.length !== method.arity || args.some(n => !Number.isInteger(n) || n < -2147483648 || n > 2147483647))
    throw new RangeError('expected signed 32-bit Ruby method arguments');

  let provider, context;
  const bindings = {
    open: new WebAssembly.Suspending(async index => {
      if (index !== entry || provider) throw Error('unexpected method entry');
      provider = (await loadVM()).exports;
      if (provider.memory.buffer === caller.exports.memory.buffer) throw Error('shared provider memory');
      const identity = provider.capture_id();
      if (identity.length !== token.length || identity.some((word, i) => (word >>> 0) !== token[i]))
        throw Error('provider plan mismatch');
      context = provider['open_' + index]();
      observe({op: 'open', entry});
    }),
    put(slot, value) {
      provider['put_' + entry](context, slot, value);
      observe({op: 'put', slot, value: value.toString(), bytes: 8});
    },
    invoke(site) {
      const status = provider['invoke_' + entry](context, site);
      observe({op: 'invoke', site, status});
      if (status !== 0) throw Error('guest Proc#call failed (status ' + status + ')');
    },
    get(slot) {
      const value = provider['get_' + entry](context, slot);
      observe({op: 'get', slot, value: value.toString(), bytes: 8});
      return value;
    }
  };
  const caller = await WebAssembly.instantiate(callerModule, {vm: bindings});
  const memory = new DataView(caller.exports.memory.buffer);
  for (const [i, n] of args.entries()) memory.setInt32(4 * i, n, true);
  const out = 256;
  await WebAssembly.promising(caller.exports['run_' + entry])(0, out);
  return Array.from({length: method.results}, (_, i) => memory.getBigInt64(out + 8 * i, true));
}
