// For byte-compatible patterns use one private-use character per high
// byte. Indices are byte offsets even when the input is invalid UTF-8.
// The compiler excludes Unicode properties, folding and high literals.
function byteSubject(input) {
  if (!(input instanceof Uint8Array)) throw Error("expected binary Regexp input");
  let text = "";
  for (const byte of input) text += String.fromCharCode(byte < 128 ? byte : 0xe000 + byte);
  return text;
}

function byteSpans(ranges) {
  return ranges?.map(pair => pair ? {start: BigInt(pair[0]), end: BigInt(pair[1])} : null) ?? null;
}

export function searchRegexpBytes(pattern, source, options, input, offset) {
  const text = byteSubject(input);
  if (offset < 0 || offset > text.length) return {ok: null};
  const decoder = new TextDecoder("utf-8", {fatal: true, ignoreBOM: true});
  const [re, visible] = pattern(typeof source === "string" ? source : decoder.decode(source), Number(options));
  re.lastIndex = Number(offset);
  const match = re.exec(text);
  return {ok: match ? byteSpans(visible(match.indices)) : null};
}

// Ruby replacement syntax works on visible captures, including the captures
// that the translator moves or hides. Keep UTF-16 offsets inside the matcher
// and convert only the last match to the byte offsets used by MatchData.
export function replaceRegexp(pattern, source, options, input, template, first = false, binary = false) {
  const decoder = new TextDecoder("utf-8", {fatal: true, ignoreBOM: true});
  const decode = value => typeof value === "string" ? value : decoder.decode(value);
  input = binary ? byteSubject(input) : decode(input);
  template = decode(template);
  const [re, visible, named] = pattern(decode(source), Number(options));
  const chunks = [];
  let size = 0, copied = 0, last = null;
  const add = text => {
    if (!text) return;
    size += text.length;
    if (size > 1_048_576) throw Error("Regexp replacement output limit");
    chunks.push(text);
  };
  const terms = template.split(/(\\k<[^>]*>|\\[\s\S])/u);
  const capture = i => last[i] && input.slice(...last[i]);
  for (let pos = 0; pos <= input.length;) {
    re.lastIndex = pos;
    const match = re.exec(input);
    if (!match) break;
    last = visible(match.indices);
    const [start, end] = last[0];
    add(input.slice(copied, start));
    for (let i = 0; i < terms.length; i++) {
      if (!(i & 1)) { add(terms[i]); continue; }
      const token = terms[i][1];
      if (token >= "0" && token <= "9") {
        if (token === "0" || named.size === 0) add(capture(Number(token)));
      } else if (token === "k" && terms[i].length > 2) {
        const indices = named.get(terms[i].slice(3, -1));
        if (!indices) throw Error("undefined group name reference");
        const index = indices.findLast(n => last[n]);
        if (index) add(capture(index));
      } else if (token === "&") add(capture(0));
      else if (token === "\\") add("\\");
      else if (token === "`") add(input.slice(0, start));
      else if (token === "'") add(input.slice(end));
      else if (token === "+") {
        let k = last.length - 1;
        while (k > 0 && !last[k]) k--;
        if (k) add(capture(k));
      } else add(terms[i]);
    }
    copied = end;
    if (first) break;
    pos = start === end ? end + (input.codePointAt(end) > 0xffff ? 2 : 1) : end;
  }
  add(input.slice(copied));
  if (binary) {
    const output = Uint8Array.from(chunks.join(""), ch => {
      const value = ch.charCodeAt(0);
      if (value < 128) return value;
      if (value < 0xe080 || value > 0xe0ff) throw Error("unexpected binary Regexp output");
      return value - 0xe000;
    });
    return {ok: {output, "last-match": byteSpans(last)}};
  }
  if (last) {
    const points = new Map(last.filter(Boolean).flat().map(offset => [offset, null]));
    let bytes = 0, offset = 0;
    for (const ch of input) {
      if (points.has(offset)) points.set(offset, BigInt(bytes));
      const cp = ch.codePointAt(0);
      bytes += cp < 128 ? 1 : cp < 2048 ? 2 : cp < 65536 ? 3 : 4;
      offset += ch.length;
    }
    points.set(offset, BigInt(bytes));
    last = last.map(range => {
      if (!range) return null;
      const start = points.get(range[0]), end = points.get(range[1]);
      if (start == null || end == null) throw Error("Regexp match splits a Unicode character");
      return {start, end};
    });
  }
  return {ok: {text: chunks.join(""), "last-match": last}};
}
