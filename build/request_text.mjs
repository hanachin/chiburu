// The engine supplies the JS String Builtins. Only UTF-8 conversions,
// frame accounting, ASCII replacement and HTTP delivery need this bridge.
const encoder = new TextEncoder();
const decoder = new TextDecoder("utf-8", {fatal: true, ignoreBOM: true});

export const bridge = {
  "decode-ref": (ptr, n, request) => request.text.decode(ptr, n),
  write: (text, ptr, n, request) => request.text.write(text, ptr, n),
  measure: (text, request) => request.text.store(text).bytes,
  reserve: (start, size, request) => request.text.reserve(start, size),
  "substitute-ascii": (value, bytes, ptr, request) => request.text.substitute(value, bytes, ptr),
  offer: (text, bytes, cursor, request) => request.text.offer(text, bytes, cursor),
};

export function bindText(wasm, state, take) {
  const {store, keep, measured, offer, enableResponse, responseBody} =
    textCodec((text, bytes, characters) => ({text, bytes, characters}));
  let body, bodyStart, gaps, table, tableAt, scratch;
  function snapshot(bytes, base, bodySize) {
    if (!bodySize) return;
    body = bytes.subarray(bytes.length - bodySize);
    bodyStart = base + bytes.length - bodySize;
  }
  function reserve(start, size) {
    (gaps ??= []).push({start, end: start + size});
  }
  function substitute(value, bytes, ptr) {
    // The one-byte rules are numbered consecutively from one. Only
    // their records are needed here. Read replacement bytes on a hit.
    // Repeated escapes in a template share one immutable table.
    if (tableAt !== ptr) {
      const rules = take(ptr, 128);
      table = new DataView(take(ptr, 264 + 8 * Math.max(...rules)).buffer);
      tableAt = ptr;
    }
    return substituteAscii(value, {text: value, bytes}, ptr, table, decode, value => value);
  }
  function decode(ptr, n) {
    // Rack's body is a borrowed immutable span. Ruby edits replace the
    // header. Only our own encoded snapshot may back a decode, never
    // bytes supplied to callBytes or the caller's mutable body array.
    const data = body && ptr >= bodyStart && n >= 0 && ptr + n <= bodyStart + body.length
      ? body.subarray(ptr - bodyStart, ptr - bodyStart + n)
      : take(Math.abs(ptr), n);
    try { return decoder.decode(data); }
    catch (error) { if (error instanceof TypeError) return null; throw error; }
  }
  function write(value, p, n) {
    // Column names and other short strings are often read as bytes.
    // The transfer is synchronous and never retains the scratch space.
    const bytes = n > 256 ? new Uint8Array(n) : (scratch ??= new Uint8Array(256));
    const {read, written} = encoder.encodeInto(value, bytes);
    if (read !== value.length || written !== n) throw Error("guest text size");
    wasm.write_frame(new DataView(bytes.buffer, 0, n), p, n, state);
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
  return {store, offer, enableResponse, responseBody, reserve, decode, substitute, write, fields, snapshot, ranges};
}
