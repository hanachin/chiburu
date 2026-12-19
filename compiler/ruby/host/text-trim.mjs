// Match web_string_trim on a well-formed JS string. Chiburu recognizes ASCII
// spaces and removes NUL only on the right. JS trim() has different rules.
export function trimText(mode, bytes, text) {
  let start = 0, end = text.length;
  if (mode & 1) {
    start = text.search(/[^\t-\r ]/);
    if (start < 0) return "";
  }
  if (mode & 2) {
    // On ASCII the built-in skips exactly the space bytes. Continue
    // below if a NUL interrupted that run.
    if (bytes === text.length) end = text.trimEnd().length;
    while (end > start) {
      const c = text.charCodeAt(end - 1);
      if (c !== 0 && c !== 32 && (c < 9 || c > 13)) break;
      end--;
    }
  }
  // mruby's copying UTF-8 trim uses the remaining byte count as a
  // character count. Each excess byte keeps one trailing ASCII character.
  // UTF-16 length overcounts by one per surrogate pair.
  if ((mode & 4) && end < text.length && bytes !== text.length) {
    let limit = end + bytes - text.length;
    for (let i = start; i < end && limit < text.length; i++) {
      if (text.codePointAt(i) > 0xffff) { limit++; i++; }
    }
    end = limit;
  }
  return text.slice(start, end);
}
