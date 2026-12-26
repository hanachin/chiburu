// A module has one link. No link captures external capabilities or a
// mutable "current request", even while multiple JSPI calls are suspended.
const linked = new WeakMap();
const limit = 1048576;

function readFrame(wasm, state, p, n) {
  if (p < 0 || n < 0 || n > limit || p + n > 67108864) throw Error("WIT frame bounds");
  const output = new Uint8Array(n);
  if (n) wasm.read_frame(new DataView(output.buffer), p, n, state);
  return output;
}

// Byte transfer and response assembly are scoped to one Ruby state.
// This closure must never capture the caller's external capabilities.
function transfer(wasm, state, libraries, asyncHost, rowFlags) {
  const io = {put, take, putRack, libraries, asyncHost, rowFlags, text: textHost?.bindText(wasm, state, byteLiterals)};
  function write(bytes, p) {
    wasm.write_frame(new DataView(bytes.buffer, bytes.byteOffset, bytes.length), p, bytes.length, state);
  }
  function allocate(n) {
    if (!wasm.alloc_request) return wasm.alloc_input(n, state);
    // Bit zero proves the default query handler. Other bits select the
    // row format independently for each packaged operation on this call.
    const query = libraries?.query && libraries.query === defaults.query;
    return wasm.alloc_request(n, (query ? 1 : 0) | rowFlags, state);
  }
  function put(input, storage, initial = false) {
    if (input.length > limit) throw Error("WIT output limit");
    const p = initial ? allocate(input.length) : wasm.alloc_input(input.length, state);
    write(input, p);
    storage?.attach(p, input.length);
    return [p, input.length];
  }
  // The validated WIT prefix has an empty trailing list for a snapshot.
  // Its logical size was charged before this private representation is used.
  function inlineBody(body, owned) {
    if (body.length < 64 || !wasm.defer_body) return body.length;
    io.body = owned ? body : new Uint8Array(body);
    io.start = wasm.defer_body(body.length, io.body[body.length - 1], state);
    return 0;
  }
  function putRack({fields, body}, http) {
    const input = io.text?.fields();
    // The last word is the length of the trailing list<u8>. Put its
    // payload directly at the final offset, without staging a second copy.
    const prefix = codec.encode(entry[0], {fields, body: new Uint8Array()}, undefined, input, input && acceptedFields);
    let remaining = limit - prefix.length - (input?.referenced ?? 0);
    if (body.length > remaining) {
      if (http) throw bodyTooLarge;
      throw Error("WIT frame limit");
    }
    remaining -= body.length;
    if (http?.header) {
      io.header = (key, probe) => {
        const value = http.header(key, probe);
        if (value !== null && !probe) {
          remaining -= 8 + key.length + input.keep(value).bytes;
          if (remaining < 0) throw bodyTooLarge;
        }
        return value;
      };
    }
    const inline = inlineBody(body, http?.owned);
    new DataView(prefix.buffer, prefix.byteOffset).setUint32(prefix.length - 4, inline, true);
    const length = prefix.length + inline;
    const base = allocate(length);
    write(prefix, base);
    input?.attach(base, prefix.length);
    if (http?.stream && wasm.defer_stream) {
      wasm.defer_stream(state);
      io.receive = async () => {
        const bytes = await rackRequestBody(http.stream, Math.min(http.limit, remaining));
        remaining -= bytes.length;
        if (!inlineBody(bytes, true)) return [0, 0];
        return put(bytes);
      };
    } else if (inline) {
      write(body, base + prefix.length);
    }
    return [base, length];
  }
  function take(p, n) {
    return readFrame(wasm, state, p, n);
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
  bridge["request-header"] = (key, probe, state) => transfers.get(state)?.header?.(key, probe) ?? null;
  const receive = state => transfers.get(state).receive();
  bridge["fetch-body"] = canDeferBody ? new WebAssembly.Suspending(receive) : receive;
  const suspending = host?.bindServices(imports, operations, canDeferBody, transfers);
  const wasm = new WebAssembly.Instance(module, imports).exports;
  const enter = suspending ? WebAssembly.promising(wasm.wit_call) : wasm.wit_call;
  const resume = !suspending && wasm.defer_stream && canDeferBody ? WebAssembly.promising(wasm.wit_call) : enter;
  async function run(bytes, services, libraries, asyncHost, rackInput, http, rowFlags) {
    if (asyncHost && !canDeferBody) throw Error("JSPI unavailable");
    const state = wasm.new_ruby_state();
    const io = transfer(wasm, state, libraries, asyncHost, rowFlags);
    const {put, take, text} = io;
    if (!rackInput && (!(bytes instanceof Uint8Array) || bytes.length > limit)) throw Error("WIT input limit");
    if (http) text?.enableResponse();
    const [base, length] = rackInput ? io.putRack(rackInput, http) : put(bytes, undefined, true);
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
