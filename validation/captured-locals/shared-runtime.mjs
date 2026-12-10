export async function startRequest(caller, loadModule, importsFor) {
  let provider, context, current, busy = false, failed = false;
  const vm = {
    open: new WebAssembly.Suspending(async entry => {
      if (entry !== current) throw Error('unexpected capture entry');
      if (!provider) {
        const {attachProvider} = await import('./shared-provider.mjs');
        provider = await attachProvider(caller, aot.exports.memory, loadModule, importsFor);
      }
      context = provider['open_' + entry]();
      return provider.capture_env(context);
    }),
    invoke(site) {
      if (provider['invoke_' + current](context, site) !== 0) throw Error('guest lambda failed');
    }
  };
  const aot = await WebAssembly.instantiate(caller, {vm});
  const memory = aot.exports.memory;
  return {
    memory,
    async run(entry, method, args) {
      if (failed || busy) throw Error('inactive or busy capture request');
      if (!method || !Array.isArray(args) || args.length !== method.arity ||
          args.some(v => !Number.isInteger(v) || v < -2147483648 || v > 2147483647))
        throw new RangeError('expected signed 32-bit Ruby method arguments');
      const input = 16, output = 256;
      current = entry;
      busy = true;
      try {
        const before = new DataView(memory.buffer);
        args.forEach((v,i)=>before.setInt32(input+i*4, v, true));
        const run = aot.exports['run_' + entry];
        if (method.closures.length) await WebAssembly.promising(run)(input,output);
        else run(input,output);
        // memory.grow can replace the JS buffer while Wasm is suspended.
        const after = new DataView(memory.buffer);
        return Array.from({length:method.results},(_,i)=>after.getBigInt64(output+i*8,true).toString());
      } catch (e) {
        failed = true;
        throw e;
      } finally {
        busy = false;
      }
    }
  };
}
