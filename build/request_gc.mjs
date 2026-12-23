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
  const io = {put, take, putRack, libraries, asyncHost, text: textHost?.bindText(wasm, state)};
  function write(bytes, p) {
    wasm.write_frame(new DataView(bytes.buffer, bytes.byteOffset, bytes.length), p, bytes.length, state);
  }
  function put(input, storage) {
    if (input.length > limit) throw Error("WIT output limit");
    const p = wasm.alloc_input(input.length, state);
    write(input, p);
    storage?.attach(p, input.length);
    return [p, input.length];
  }
  function putBody(body, p, owned) {
    if (body.length >= 64 && wasm.defer_body) {
      // Only a private snapshot can survive suspension. A caller of call
      // or fetch with an explicit body still owns its mutable buffer.
      io.body = owned ? body : new Uint8Array(body);
      io.start = p;
      wasm.defer_body(p, body.length, io.body[body.length - 1], state);
    } else if (body.length) {
      write(body, p);
    }
  }
  function putRack({fields, body}, http) {
    const input = io.text?.fields();
    // The last word is the length of the trailing list<u8>. Put its
    // payload directly at the final offset, without staging a second copy.
    const prefix = codec.encode(entry[0], {fields, body: new Uint8Array()}, undefined, input, input && acceptedFields);
    const remaining = limit - prefix.length - (input?.referenced ?? 0);
    if (body.length > remaining) {
      if (http) throw bodyTooLarge;
      throw Error("WIT frame limit");
    }
    new DataView(prefix.buffer, prefix.byteOffset).setUint32(prefix.length - 4, body.length, true);
    const length = prefix.length + body.length;
    const base = wasm.alloc_input(length, state);
    write(prefix, base);
    input?.attach(base, prefix.length);
    if (http?.stream && wasm.defer_stream) {
      wasm.defer_stream(state);
      io.receive = async () => {
        const bytes = await rackRequestBody(http.stream, Math.min(http.limit, remaining));
        const p = wasm.alloc_input(bytes.length, state);
        putBody(bytes, p, true);
        return [p, bytes.length];
      };
    } else {
      putBody(body, base + prefix.length, http?.owned);
    }
    return [base, length];
  }
  function take(p, n, reserved) {
    return readFrame(wasm, state, p, n, reserved);
  }
  return io;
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
  const bridge = imports["chiburu:bridge/v1"] = strings?.bridge ?? Object.create(null);
  const receive = state => transfers.get(state).receive();
  bridge["fetch-body"] = canDeferBody ? new WebAssembly.Suspending(receive) : receive;
  const suspending = host?.bindServices(imports, operations, canDeferBody, transfers);
  const wasm = new WebAssembly.Instance(module, imports).exports;
  const enter = suspending ? WebAssembly.promising(wasm.wit_call) : wasm.wit_call;
  const resume = !suspending && wasm.defer_stream && canDeferBody ? WebAssembly.promising(wasm.wit_call) : enter;
  async function run(bytes, services, libraries, asyncHost, rackInput, http) {
    if (asyncHost && !canDeferBody) throw Error("JSPI unavailable");
    const state = wasm.new_ruby_state();
    const io = transfer(wasm, state, libraries, asyncHost);
    const {put, take, text} = io;
    if (!rackInput && (!(bytes instanceof Uint8Array) || bytes.length > limit)) throw Error("WIT input limit");
    if (http) text?.enableResponse();
    const [base, length] = rackInput ? io.putRack(rackInput, http) : put(bytes);
    let result;
    if (host || strings || io.receive) transfers.set(state, io);
    try {
      result = await (io.receive ? resume : enter)(base, length, state, services);
    } finally {
      transfers.delete(state);
    }
    const [status, p, n] = result;
    if (status !== 0) throw Error("uncaught Guest exception at typed entry");
    const frame = take(p, n);
    if (!http) return frame;
    // Fetch copies byte chunks into Headers and Response synchronously.
    const response = codec.decode(entry[1], frame, undefined, true);
    if (text) response.body = text.responseBody(response.body, p + n, n);
    return response;
  }
  linked.set(module, run);
  return run;
}
