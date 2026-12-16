// The only shared cache associates code with code. No entry holds an app's
// services, an in-flight request or a "current" binding, even across JSPI.
const linked = new WeakMap();
const limit = 1048576;

export function link(module, operations) {
  const cached = linked.get(module);
  if (cached) return cached;
  const imports = Object.create(null);
  const frame = imports["chiburu:frame/v1"] = Object.create(null);
  for (const name of ["getInt32", "getUint8", "setInt32", "setUint8"]) {
    frame[name] = Function.prototype.call.bind(DataView.prototype[name]);
  }
  if (textHost) imports["chiburu:bridge/v1"] = textHost.bridge;
  const jspi = typeof WebAssembly.Suspending === "function" && typeof WebAssembly.promising === "function";
  const suspending = host?.bindServices(imports, operations, jspi);
  const wasm = new WebAssembly.Instance(module, imports).exports;
  const enter = suspending ? WebAssembly.promising(wasm.wit_call) : wasm.wit_call;
  async function run(bytes, services, asyncHost, rackInput, http) {
    if (asyncHost && !jspi) throw Error("JSPI unavailable");
    const request = {services, put, take, asyncHost};
    const state = wasm.new_request(request);
    const text = request.text = textHost?.bindText(wasm, state, take);
    // The GC array is opaque to JS. Transfer complete words and an exact
    // tail so reading one frame can never include bytes of a neighbour.
    function put(input, storage) {
      if (input.length > limit) throw Error("WIT output limit");
      const p = wasm.alloc_input(input.length, state);
      const view = new DataView(input.buffer, input.byteOffset, input.length);
      wasm.write_frame(view, p, input.length, state);
      storage?.attach(p, input.length);
      return [p, input.length];
    }
    function take(p, n, reserved) {
      if (p < 0 || n < 0 || n > limit || p + n > 67108864) throw Error("WIT frame bounds");
      const output = new Uint8Array(n);
      // Reserved spans preserve canonical sizes and offsets. Transfer only
      // the intervening bytes. A failed encoding can leave an older range
      // outside this frame, which cannot affect a subsequent allocation.
      let cursor = p;
      if (reserved) for (const {start, end} of reserved) {
        if (end <= p) continue;
        if (start < cursor || end > p + n) throw Error("WIT reserved span");
        wasm.read_frame(new DataView(output.buffer, cursor - p), cursor, start - cursor, state);
        cursor = end;
      }
      if (cursor < p + n) wasm.read_frame(new DataView(output.buffer, cursor - p), cursor, p + n - cursor, state);
      return output;
    }
    const input = rackInput && text.fields();
    if (input) bytes = codec.encode(entry[0], rackInput, undefined, input, acceptedFields);
    if (!(bytes instanceof Uint8Array) || bytes.length > limit) throw Error("WIT input limit");
    if (http) text.enableResponse();
    const [base, length] = put(bytes, input);
    if (input) text.snapshot(bytes, base, rackInput.body.length);
    const [status, p, n] = await enter(base, length, state);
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
