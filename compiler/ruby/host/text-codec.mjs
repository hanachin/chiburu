// Only the built-in serializers have a proven UTF-8 width. Keep this
// representation private to the binding, out of the public WIT codec.
function MeasuredText(text, bytes) {
  this.text = text;
  this.bytes = bytes;
}

const nonASCII = /[^\x00-\x7f]/;

export function textCodec(add) {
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
  return {store, keep, offer, responseBody, enableResponse() { http = true; }, measured: (text, bytes) => new MeasuredText(text, bytes)};
}
