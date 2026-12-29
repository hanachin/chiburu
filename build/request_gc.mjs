function putRack(wasm, state, io, {fields, body}, http) {
  const {allocate, write, put} = io;
  // The validated WIT prefix has an empty trailing list for a snapshot.
  // Its logical size was charged before this private representation is used.
  function inlineBody(body, owned) {
    if (body.length < 64 || !wasm.defer_body) return body.length;
    io.body = owned ? body : new Uint8Array(body);
    io.start = wasm.defer_body(body.length, io.body[body.length - 1], state);
    return 0;
  }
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

export function link(module, operations) {
  const cached = linked.get(module);
  if (cached) return cached;
  const {wasm, transfers, strings, suspending} = connect(module, operations, canDeferBody, readFrame, (bridge, transfers) => {
    bridge["materialize-body"] = (start, size, state) => {
      const input = transfers.get(state);
      if (!input?.body || size !== input.body.length || start < 0 || start + size > 67108864) throw Error("invalid body transfer");
      wasm.write_frame(new DataView(input.body.buffer, input.body.byteOffset, size), start, size, state);
    };
    bridge["borrow-body"] = (target, start, size, state) => {
      const input = transfers.get(state);
      const from = start - input.start;
      if (from < 0 || size < 0 || from + size > input.body.length) throw Error("invalid body span");
      input.text.borrow(target, input.body.subarray(from, from + size));
    };
    bridge.offer = (text, bytes, cursor, state) => transfers.get(state)?.text?.offer(text, bytes, cursor) ?? 0;
    bridge["request-header"] = (key, probe, state) => transfers.get(state)?.header?.(key, probe) ?? null;
    const receive = state => transfers.get(state).receive();
    bridge["fetch-body"] = canDeferBody ? new WebAssembly.Suspending(receive) : receive;
  });
  const enter = suspending ? WebAssembly.promising(wasm.wit_call) : wasm.wit_call;
  const resume = !suspending && wasm.defer_stream && canDeferBody ? WebAssembly.promising(wasm.wit_call) : enter;
  async function run(bytes, services, libraries, asyncHost, rackInput, http, rowFlags) {
    if (asyncHost && !canDeferBody) throw Error("JSPI unavailable");
    const state = wasm.new_ruby_state();
    const io = transfer(wasm, state, libraries, asyncHost, rowFlags);
    const {put, take, text} = io;
    if (!rackInput && (!(bytes instanceof Uint8Array) || bytes.length > limit)) throw Error("WIT input limit");
    if (http) text?.enableResponse();
    const [base, length] = rackInput ? putRack(wasm, state, io, rackInput, http) : put(bytes, undefined, true);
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
