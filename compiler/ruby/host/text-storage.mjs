// A binding serves one request. IDs never cross instances or escape via Rack.
// Only the built-in serializers have a proven UTF-8 width. Keep this
// representation private to the binding, out of the public WIT codec.
function MeasuredText(text, bytes) {
  this.text = text;
  this.bytes = bytes;
}

// These codecs never stream. Only the handle table belongs to a request.
const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', {fatal: true, ignoreBOM: true});
const nonASCII = /[^\x00-\x7f]/;

export function textStorage(memory, base = 0, literals) {
  const values = [null];
  // text/v2 handles carry a fact about immutable bytes, independent of
  // Ruby encoding. For well-formed text only ASCII has equal UTF-8 and
  // UTF-16 lengths. Bit 31 is reserved for references in private frames.
  const ASCII = 0x40000000;
  function add(text, bytes, characters) {
    const slot = values.length;
    if (slot >= ASCII) throw Error('guest text reference limit');
    const id = slot | (bytes === text.length ? ASCII : 0);
    values[slot] = {id, text, bytes, characters};
    return id;
  }
  function entryFor(id) {
    const entry = values[id & (ASCII - 1)];
    return entry && entry.id === id ? entry : null;
  }
  function lookup(id) {
    const entry = entryFor(id);
    if (!entry) throw Error('invalid guest text reference');
    return entry;
  }
  // Let the engine skip the ASCII prefix. Only the remaining code units
  // can change the byte count or form an unpaired surrogate.
  function store(text) {
    const start = text.search(nonASCII);
    if (start < 0) return add(text, text.length, text.length);
    let bytes = text.length, characters = text.length;
    for (let i = start; i < text.length; i++) {
      const code = text.charCodeAt(i);
      if (code < 128) continue;
      if (code < 2048) bytes++;
      else {
        if (code >= 0xd800 && code <= 0xdfff) {
          if (code >= 0xdc00) return 0;
          const low = text.charCodeAt(++i);
          if (!(low >= 0xdc00 && low <= 0xdfff)) return 0;
          characters--;
        }
        // A BMP character takes 3 bytes for 1 unit, a pair 4 for 2.
        bytes += 2;
      }
    }
    return add(text, bytes, characters);
  }
  function keep(text, rack = false) {
    if (text instanceof MeasuredText) return add(text.text, text.bytes);
    if (typeof text !== 'string') throw Error('WIT string');
    if (text.length > 1048576) throw Error('WIT frame limit');
    const id = store(text);
    // Rack values are list<u8>. Preserve TextEncoder's replacement
    // semantics for isolated surrogates, without a separate preflight.
    if (!id && !rack) throw Error('WIT string');
    return id;
  }
  function decode(ptr, size) {
    // Negative operands are emitted only for immutable module data.
    // Bound retained text even for applications with large literal tables.
    const cached = ptr < 0 && literals && size >= 0 && size < 256;
    const key = -ptr * 256 + size;
    if (cached) {
      const hit = literals.get(key);
      if (hit !== undefined) return hit;
    }
    const bytes = new Uint8Array(memory().buffer, base + Math.abs(ptr), size);
    let text;
    try { text = decoder.decode(bytes); }
    catch (error) { if (error instanceof TypeError) return null; throw error; }
    if (cached && literals.size < 256) literals.set(key, text);
    return text;
  }
  function lengthOf(entry) {
    if (entry.characters !== undefined) return entry.characters;
    let n = entry.text.length;
    if (entry.bytes !== n) {
      // Every entry is already well-formed. Only pairs affect this count.
      for (let i = 0; i < entry.text.length; i++) {
        if (entry.text.codePointAt(i) > 0xffff) { i++; n--; }
      }
    }
    return entry.characters = n;
  }
  // Only fetch opts in. A zero cursor offers a whole string before
  // allocation. Other cursors are insertion points in the compact byte
  // body. Keep arbitrary byte chunks opaque, even across UTF-8 boundaries.
  let http = false, single, parts, transferred = 0;
  function responseBody(bytes, end, frameSize) {
    if (frameSize + transferred > 1048576) throw Error('WIT entry output bounds');
    if (single !== undefined) {
      if (bytes.length) throw Error('response chunk bounds');
      return single;
    }
    if (!parts) return bytes;
    const chunks = [];
    let at = 0;
    for (const {cursor, text} of parts) {
      const next = cursor - (end - bytes.length);
      if (next < at || next > bytes.length) throw Error('response chunk bounds');
      if (next > at) chunks.push(bytes.subarray(at, next));
      chunks.push(text);
      at = next;
    }
    if (at < bytes.length) chunks.push(bytes.subarray(at));
    return bytes.length ? new Blob(chunks) : chunks.join('');
  }
  function offer(text, bytes, cursor) {
    if (!http) return 0;
    if (single !== undefined || (parts && cursor === 0)) throw Error('response chunk bounds');
    transferred += bytes;
    if (transferred > 1048576) throw Error('WIT entry output bounds');
    if (cursor === 0) single = text;
    else if (bytes) (parts ??= []).push({cursor, text});
    return 1;
  }
  const imports = {
    'response-body'(id, cursor) {
      if (!http) return 0;
      const {text, bytes} = lookup(id);
      return offer(text, bytes, cursor);
    },
    // The fatal decoder validates the bytes. Their length is already
    // known, and only the host argument needs this reference.
    decode(ptr, size) {
      const text = decode(ptr, size);
      if (text === null) return 0;
      // The argument normally goes straight to a service. Count Unicode
      // code points only if the guest actually asks for that information.
      return add(text, size, text.length === size ? size : undefined);
    },
    size: id => entryFor(id)?.bytes ?? -1,
    characters: id => lengthOf(lookup(id)),
    // The builtins take a borrowed string. Only a result that enters
    // a Ruby object or a frame needs a slot in the request table.
    'decode-ref': decode,
    'borrow-ref': id => lookup(id).text,
    'spill-ref': (text, bytes) => bytes === -1 ? store(text) : add(text, bytes),
    'response-ref': (text, bytes) => offer(text, bytes, 0),
    'substitute-ascii'(id, ptr) {
      const entry = lookup(id), text = entry.text;
      const table = new DataView(memory().buffer, base + (ptr >>> 0));
      const parts = [], replacements = [];
      let copied = 0, offset = 0, last = -1, delta = 0, replacementBytes = 0;
      for (let i = 0; i < text.length; i++) {
        const code = text.charCodeAt(i);
        if (code < 128) {
          const rule = table.getUint8(code);
          if (rule) {
            const record = 256 + 8 * rule;
            const width = table.getUint32(record + 4, true);
            replacementBytes += width;
            if (replacementBytes > 67108856) throw Error('guest text size');
            // The compiler emits the ASCII replacement table as literal data.
            const replacement = replacements[rule] ??= decode(-(ptr + table.getUint32(record, true)), width);
            if (replacement === null) throw Error('invalid substitution text');
            parts.push(text.slice(copied, i), replacement);
            copied = i + 1;
            last = offset;
            delta += width - 1;
          }
          offset++;
        } else if (code < 2048) {
          offset += 2;
        } else if (code >= 0xd800 && code <= 0xdbff) {
          // All stored strings are well-formed. Skip the low surrogate.
          i++;
          offset += 4;
        } else {
          offset += 3;
        }
      }
      if (last < 0) return [id, last, entry.bytes];
      const size = entry.bytes + delta;
      if (size > 67108856) throw Error('guest text size');
      parts.push(text.slice(copied));
      const count = entry.characters === undefined ? undefined : entry.characters + delta;
      return [add(parts.join(''), size, count), last, size];
    },
    write(id, ptr, size) {
      const entry = lookup(id);
      if (size !== entry.bytes) throw Error('guest text size');
      const out = new Uint8Array(memory().buffer, base + (ptr >>> 0), size);
      const {read, written} = encoder.encodeInto(entry.text, out);
      if (read !== entry.text.length || written !== size) throw Error('guest text write');
    },
  };
  return {imports, keep, lookup, responseBody, enableResponse() { http = true; }, measured: (text, bytes) => new MeasuredText(text, bytes)};
}
