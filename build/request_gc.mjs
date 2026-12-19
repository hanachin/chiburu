// A module has one link. No link captures external capabilities or a
// mutable "current request", even while multiple JSPI calls are suspended.
const linked = new WeakMap();
const limit = 1048576;

function readFrame(wasm, state, p, n, reserved) {
  if (p < 0 || n < 0 || n > limit || p + n > 67108864) throw Error("WIT frame bounds");
  const output = new Uint8Array(n);
  // Reserved spans preserve canonical sizes and offsets. Transfer only
  // the intervening bytes. A failed encoding can leave an older range
  // outside this frame, which cannot affect a subsequent allocation.
  let cursor = p;
  if (reserved) for (const {start, end, source} of reserved) {
    if (end <= p) continue;
    if (start < cursor || end > p + n) throw Error("WIT reserved span");
    wasm.read_frame(new DataView(output.buffer, cursor - p), cursor, start - cursor, state);
    if (source) output.set(source, start - p);
    cursor = end;
  }
  if (cursor < p + n) wasm.read_frame(new DataView(output.buffer, cursor - p), cursor, p + n - cursor, state);
  return output;
}

// Byte transfer and response assembly are scoped to one Ruby state.
// This closure must never capture the caller's external capabilities.
function transfer(wasm, state, libraries, asyncHost) {
  // The GC array is opaque to JS. Transfer complete words and an exact
  // tail so reading one frame can never include bytes of a neighbour.
  function put(input, storage, bodySize = 0) {
    if (input.length > limit) throw Error("WIT output limit");
    const p = wasm.alloc_input(input.length, state);
    const view = new DataView(input.buffer, input.byteOffset, input.length);
    // The adapter owns the encoded snapshot. Raw WIT callers always
    // transfer the complete frame, including untrusted length prefixes.
    if (bodySize >= 64 && wasm.defer_body) {
      const prefix = input.length - bodySize;
      wasm.write_frame(view, p, prefix, state);
      wasm.defer_body(p + prefix, bodySize, input[input.length - 1], state);
    } else {
      wasm.write_frame(view, p, input.length, state);
    }
    storage?.attach(p, input.length);
    return [p, input.length];
  }
  function take(p, n, reserved) {
    return readFrame(wasm, state, p, n, reserved);
  }
  return {put, take, libraries, asyncHost, text: textHost?.bindText(wasm, state)};
}

export function link(module, operations) {
  const cached = linked.get(module);
  if (cached) return cached;
  const imports = Object.create(null);
  const frame = imports["chiburu:frame/v1"] = Object.create(null);
  for (const name of ["getInt32", "getUint8", "setInt32", "setUint8"]) {
    frame[name] = Function.prototype.call.bind(DataView.prototype[name]);
  }
  const transfers = new WeakMap();
  const strings = textHost?.stringRuntime(() => wasm, readFrame, transfers);
  if (strings) imports["chiburu:bridge/v1"] = strings.bridge;
  const jspi = typeof WebAssembly.Suspending === "function" && typeof WebAssembly.promising === "function";
  const suspending = host?.bindServices(imports, operations, jspi, transfers);
  const wasm = new WebAssembly.Instance(module, imports).exports;
  const enter = suspending ? WebAssembly.promising(wasm.wit_call) : wasm.wit_call;
  async function run(bytes, services, libraries, asyncHost, rackInput, http) {
    if (asyncHost && !jspi) throw Error("JSPI unavailable");
    const state = wasm.new_ruby_state();
    const io = transfer(wasm, state, libraries, asyncHost);
    const {put, take, text} = io;
    const input = rackInput && text.fields();
    if (input) bytes = codec.encode(entry[0], rackInput, undefined, input, acceptedFields);
    if (!(bytes instanceof Uint8Array) || bytes.length > limit) throw Error("WIT input limit");
    if (http) text.enableResponse();
    const [base, length] = put(bytes, input, input ? rackInput.body.length : 0);
    if (input && rackInput.body.length) strings.snapshot(io, bytes, base, rackInput.body.length);
    let result;
    if (host || strings) transfers.set(state, io);
    try {
      result = await enter(base, length, state, services);
    } finally {
      transfers.delete(state);
    }
    const [status, p, n] = result;
    if (status !== 0) throw Error("uncaught Guest exception at typed entry");
    const frame = take(p, n);
    if (!http) return frame;
    const response = codec.decode(entry[1], frame);
    response.body = text.responseBody(response.body, p + n, n);
    return response;
  }
  linked.set(module, run);
  return run;
}
