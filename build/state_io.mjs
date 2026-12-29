// A module has one link. No link captures external capabilities or a
// mutable "current request", even while multiple JSPI calls are suspended.
const linked = new WeakMap();
const limit = 1048576;

function readFrame(wasm, state, p, n) {
  if (n > limit) throw Error("WIT frame bounds");
  return readBytes(wasm, state, p, n);
}

// A string returned directly can grow past the service frame budget.
function readBytes(wasm, state, p, n) {
  if (p < 0 || n < 0 || p + n > 67108864) throw Error("WIT frame bounds");
  const output = new Uint8Array(n);
  if (n) wasm.read_frame(new DataView(output.buffer), p, n, state);
  return output;
}

// Service frames are scoped to one Ruby state.
// This closure must never capture the caller's external capabilities.
function transfer(wasm, state, libraries, asyncHost, rowFlags) {
  return {put, take, allocate, write, libraries, asyncHost, rowFlags, text: textHost?.bindText(wasm, state, byteLiterals)};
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
  function take(p, n) {
    return readFrame(wasm, state, p, n);
  }
}

function connect(module, operations, jspi, readText, attach) {
  const imports = Object.create(null);
  const frame = imports["chiburu:frame/v1"] = Object.create(null);
  for (const name of ["getInt32", "getUint8", "setInt32", "setUint8"]) {
    frame[name] = Function.prototype.call.bind(DataView.prototype[name]);
  }
  const transfers = new WeakMap();
  const strings = textHost?.stringRuntime(() => wasm, readText, transfers);
  const bridge = imports["chiburu:bridge/v1"] = strings?.bridge ?? Object.create(null);
  if (attach) attach(bridge, transfers);
  const suspending = host?.bindServices(imports, operations, jspi, transfers);
  const wasm = new WebAssembly.Instance(module, imports).exports;
  return {wasm, transfers, strings, suspending};
}
