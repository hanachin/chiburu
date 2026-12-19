// The standard JS String Builtins run in the engine. Supplement them with
// UTF-8 and substitution operations that work with a RubyState alone.
const encoder = new TextEncoder();
const decoder = new TextDecoder("utf-8", {fatal: true, ignoreBOM: true});
const measure = textCodec((_, bytes) => bytes).store;

export function stringRuntime(exports, readFrame, transfers) {
  // Raw states have no active transfer. They can still use the byte
  // and substitution operations without an HTTP or service binding.
  function cache(state) {
    let value = transfers.get(state);
    if (!value) transfers.set(state, value = {});
    return value;
  }
  function snapshot(io, bytes, base, size) {
    // Only the adapter's own immutable encoding can be borrowed. Never
    // retain the caller's input to callBytes or a mutable Request body.
    io.body = bytes.subarray(bytes.length - size);
    io.start = base + bytes.length - size;
  }
  function materialize(start, size, state) {
    const input = transfers.get(state);
    if (start !== input?.start || size !== input.body.length - 1) throw Error("invalid body transfer");
    exports().write_frame(new DataView(input.body.buffer, input.body.byteOffset, size), start, size, state);
  }
  function borrow(target, start, size, state) {
    const input = transfers.get(state);
    const from = start - input.start;
    if (from < 0 || size < 0 || from + size > input.body.length) throw Error("invalid body span");
    input.text.reserve(target, size, input.body.subarray(from, from + size));
  }
  function decode(ptr, n, state) {
    const input = ptr >= 0 && transfers.get(state);
    const data = input?.body && ptr >= input.start && n >= 0 && ptr + n <= input.start + input.body.length
      ? input.body.subarray(ptr - input.start, ptr - input.start + n)
      : readFrame(exports(), state, Math.abs(ptr), n);
    try { return decoder.decode(data); }
    catch (error) { if (error instanceof TypeError) return null; throw error; }
  }
  function write(value, p, n, state) {
    const bytes = n > 256 ? new Uint8Array(n) : (cache(state).scratch ??= new Uint8Array(256));
    const {read, written} = encoder.encodeInto(value, bytes);
    if (read !== value.length || written !== n) throw Error("guest text size");
    exports().write_frame(new DataView(bytes.buffer, 0, n), p, n, state);
  }
  function substitute(value, bytes, ptr, state) {
    const data = cache(state);
    if (data.tableAt !== ptr) {
      const rules = readFrame(exports(), state, ptr, 128);
      data.table = new DataView(readFrame(exports(), state, ptr, 264 + 8 * Math.max(...rules)).buffer);
      data.tableAt = ptr;
    }
    return substituteAscii(value, {text: value, bytes}, ptr, data.table, (p, n) => decode(p, n, state), s => s);
  }
  function reserve(start, size, state) {
    transfers.get(state).text.reserve(start, size);
  }
  function offer(text, bytes, cursor, state) {
    return transfers.get(state)?.text?.offer(text, bytes, cursor) ?? 0;
  }
  const bridge = {measure, write, "trim-ref": trimText, "decode-ref": decode, "substitute-ascii": substitute, reserve, offer,
    "materialize-body": materialize, "borrow-body": borrow};
  return {bridge, snapshot};
}

// WIT frame layout and HTTP response ownership belong to the invocation.
export function bindText(wasm, state) {
  const {keep, measured, offer, enableResponse, responseBody} =
    textCodec((text, bytes, characters) => ({text, bytes, characters}));
  let gaps;
  function reserve(start, size, source) {
    (gaps ??= []).push({start, end: start + size, source});
  }
  // A frame's addresses are known only after encoding and allocation.
  // Stage its writes until then. No identifier is returned to the guest.
  function fields(base = 0, length = 0) {
    let pending;
    return {
      keep, measured,
      lookup(bytes, offset) {
        if (offset === undefined) return bytes;
        if (!Number.isSafeInteger(offset) || offset < 0 || offset + 4 + bytes > length) throw Error("WIT text bounds");
        return {text: wasm.get_text(base + offset, state), bytes};
      },
      place(offset, entry) {
        entry.offset = offset;
        (pending ??= []).push(entry);
        return entry.bytes | (entry.bytes === entry.text.length ? 0x40000000 : 0);
      },
      attach(p, size) {
        if (!pending) return;
        for (const entry of pending) {
          const {offset} = entry;
          if (offset < 0 || offset + 4 > size) throw Error("WIT text offset");
          wasm.set_text(p + offset, entry.text, entry.bytes, entry.characters ?? -1, state);
        }
        pending.length = 0;
      },
    };
  }
  function ranges() {
    const result = gaps;
    gaps = undefined;
    return result;
  }
  return {offer, enableResponse, responseBody, reserve, fields, ranges};
}
