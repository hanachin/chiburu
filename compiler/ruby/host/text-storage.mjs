// A binding serves one request. IDs never cross instances or escape via Rack.
export function textStorage(memory, base = 0) {
  const values = [null];
  const encoder = new TextEncoder();
  function add(text, bytes, characters) {
    values.push({text, bytes, characters});
    return values.length - 1;
  }
  function lookup(id) {
    const entry = values[id];
    if (!entry) throw Error('invalid guest text reference');
    return entry;
  }
  function measure(text) {
    let bytes = 0, characters = 0;
    for (let i = 0; i < text.length; i++) {
      const code = text.charCodeAt(i);
      characters++;
      if (code < 128) bytes++;
      else if (code < 2048) bytes += 2;
      else if (code >= 0xd800 && code <= 0xdbff) {
        const low = text.charCodeAt(++i);
        if (!(low >= 0xdc00 && low <= 0xdfff)) throw Error('WIT string');
        bytes += 4;
      } else {
        if (code >= 0xdc00 && code <= 0xdfff) throw Error('WIT string');
        bytes += 3;
      }
    }
    return {bytes, characters};
  }
  function keep(text) {
    if (text.length > 1048576) throw Error('WIT frame limit');
    const {bytes, characters} = measure(text);
    return add(text, bytes, characters);
  }
  const decoder = new TextDecoder('utf-8', {fatal: true, ignoreBOM: true});
  function decode(ptr, size) {
    const bytes = new Uint8Array(memory().buffer, base + (ptr >>> 0), size);
    try { return decoder.decode(bytes); }
    catch (error) { if (error instanceof TypeError) return null; throw error; }
  }
  function advance(text, index, count) {
    while (count-- > 0) index += text.codePointAt(index) > 65535 ? 2 : 1;
    return index;
  }
  const imports = {
    size: id => values[id]?.bytes ?? -1,
    characters: id => lookup(id).characters,
    equal: (a,b) => lookup(a).text === lookup(b).text,
    'trim-unchanged'(id, mode) {
      const text = lookup(id).text;
      const space = code => code === 32 || (code >= 9 && code <= 13);
      const last = text.charCodeAt(text.length - 1);
      return !((mode & 1) && space(text.charCodeAt(0))) &&
        !((mode & 2) && (last === 0 || space(last)));
    },
    'equal-bytes'(id, ptr, size) {
      return lookup(id).text === decode(ptr, size);
    },
    'concat-bytes'(id, ptr, size, prepend) {
      const other = decode(ptr, size);
      if (other === null) return 0;
      const left = lookup(id), total = left.bytes + size;
      if (total > 67108864) throw Error('guest text size');
      const count = other.length === size ? size : measure(other).characters;
      return add(prepend ? other + left.text : left.text + other, total, count + left.characters);
    },
    slice(id, first, count, single) {
      const entry = lookup(id), length = BigInt(entry.characters);
      if (first < 0n) first += length;
      if (count < 0n || first < 0n || first > length || (single && first === length)) return 0;
      const n = Number(count < length - first ? count : length - first);
      const simple = entry.text.length === entry.characters;
      const begin = simple ? Number(first) : advance(entry.text, 0, Number(first));
      const end = simple ? begin + n : advance(entry.text, begin, n);
      const value = entry.text.slice(begin, end);
      const bytes = entry.bytes === entry.characters ? n : measure(value).bytes;
      return add(value, bytes, n);
    },
    concat(a,b) {
      const left = lookup(a), right = lookup(b);
      const size = left.bytes + right.bytes;
      if (size > 67108864) throw Error('guest text size');
      return add(left.text + right.text, size, left.characters + right.characters);
    },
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
            const replacement = replacements[rule] ??= decoder.decode(
              new Uint8Array(table.buffer, table.byteOffset + table.getUint32(record, true), width));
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
      return [add(parts.join(''), size, entry.characters + delta), last, size];
    },
    write(id, ptr, size) {
      const entry = lookup(id);
      if (size !== entry.bytes) throw Error('guest text size');
      const out = new Uint8Array(memory().buffer, base + (ptr >>> 0), size);
      const {read, written} = encoder.encodeInto(entry.text, out);
      if (read !== entry.text.length || written !== size) throw Error('guest text write');
    },
  };
  return {imports, keep, lookup};
}
