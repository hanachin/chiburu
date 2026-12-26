import {textCodec} from "../compiler/ruby/host/text-codec.mjs";
import {substituteAscii} from "../compiler/ruby/host/text-substitution.mjs";
import {trimText} from "../compiler/ruby/host/text-trim.mjs";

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
  function materialize(start, size, state) {
    const input = transfers.get(state);
    if (!input?.body || size !== input.body.length || start < 0 || start + size > 67108864) throw Error("invalid body transfer");
    exports().write_frame(new DataView(input.body.buffer, input.body.byteOffset, size), start, size, state);
  }
  function borrow(target, start, size, state) {
    const input = transfers.get(state);
    const from = start - input.start;
    if (from < 0 || size < 0 || from + size > input.body.length) throw Error("invalid body span");
    input.text.borrow(target, input.body.subarray(from, from + size));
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
  function offer(text, bytes, cursor, state) {
    return transfers.get(state)?.text?.offer(text, bytes, cursor) ?? 0;
  }
  const bridge = {measure, write, "trim-ref": trimText, "decode-ref": decode, "substitute-ascii": substitute, offer,
    "materialize-body": materialize, "borrow-body": borrow};
  return {bridge};
}

// WIT frame layout and HTTP response ownership belong to the invocation.
export function bindText(wasm, state, literals) {
  const {keep, measured, offer, enableResponse, responseBody} =
    textCodec((text, bytes, characters) => ({text, bytes, characters}));
  // Like a text reference, a borrowed body span belongs to the exact
  // address of its marker in one request. Consume the map on dispatch.
  let spans;
  function borrow(target, source) {
    (spans ??= new Map()).set(target, source);
  }
  // A frame's addresses are known only after encoding and allocation.
  // Stage its writes until then. No identifier is returned to the guest.
  function fields(base = 0, length = 0) {
    const sources = spans;
    spans = undefined;
    let pending, remaining = 1048576 - length;
    function charge(offset, bytes) {
      // The physical frame includes the marker. Charge the omitted payload
      // to the same logical budget, including references inside a JSON tree.
      if (!Number.isSafeInteger(offset) || offset < 0 || offset + 4 > length ||
          !Number.isSafeInteger(bytes) || bytes < 0 || bytes > remaining) throw Error("WIT field bounds");
      remaining -= bytes;
    }
    return {
      keep, measured, packed: true, referenced: 0,
      lookup(bytes, offset) {
        if (offset === undefined) return bytes;
        charge(offset, bytes);
        return {text: wasm.get_text(base + offset, state), bytes};
      },
      body(bytes, offset) {
        // The high bit already selected a packed byte list. The next
        // bit selects a module constant instead of a request body span.
        if (bytes >= 0x40000000) {
          const literal = literals?.[bytes - 0x40000000];
          if (!literal) throw Error("WIT byte literal");
          charge(offset, literal.length);
          return literal.slice();
        }
        charge(offset, bytes);
        const source = sources?.get(base + offset);
        if (source?.length !== bytes) throw Error("WIT body span");
        // Providers may retain or mutate the argument across suspension.
        return new Uint8Array(source);
      },
      place(offset, entry) {
        this.referenced += entry.bytes;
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
  return {offer, enableResponse, responseBody, borrow, fields};
}
