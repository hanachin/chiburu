// The public API is synchronous. Library services use the same frame
// transfers as Rack. No asynchronous host capabilities are required.
export function link(module, operations) {
  const cached = linked.get(module);
  if (cached) return cached;
  const {wasm, transfers} = connect(module, operations, false, readBytes);
  function run(input, services, libraries) {
    if (typeof input !== "string" || !input.isWellFormed()) throw TypeError("expected a Unicode string");
    if (input.length > limit) throw RangeError("string input exceeds 1 MiB");
    const state = wasm.new_ruby_state();
    if (host) transfers.set(state, transfer(wasm, state, libraries, false, 0));
    try {
      const [status, output] = wasm.wit_call(input, state, services);
      if (status === 2) throw RangeError("string input exceeds 1 MiB");
      if (status !== 0) throw Error("uncaught Ruby exception in exported function");
      if (typeof output !== "string") throw TypeError("Ruby result is not valid UTF-8");
      return output;
    } finally {
      transfers.delete(state);
    }
  }
  linked.set(module, run);
  return run;
}
