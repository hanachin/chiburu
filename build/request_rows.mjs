// The public WIT record is the budget even when adjacent rows share a
// header. Only bundled adapters guarantee zero-width variable payloads
// in inactive fields. Validate and charge application payloads as written.
export function rowWriter({entries, key, tag, arms, skipped, names}) {
  const word = {kind: "u32"};
  function record(fields, value) {
    if (!value || typeof value !== "object" || Array.isArray(value) ||
        Object.keys(value).length !== Object.keys(fields).length ||
        !Object.keys(fields).every(name => Object.hasOwn(value, name))) throw Error("WIT record");
  }
  return function writeRows(type, rows, emit, charge, encode) {
    const fields = type.fields[entries].args[0].fields;
    let previous, headerBytes;
    for (const row of rows) {
      if (names) record(type.fields, row);
      const cells = row[entries];
      if (!Array.isArray(cells) || cells.length > 4096) throw Error("WIT list");
      const repeat = previous?.length === cells.length && cells.every((cell, i) =>
        cell[key] === previous[i][key] && (!tag || cell[tag] === previous[i][tag]));
      emit(word, repeat ? 0xffffffff : cells.length);
      if (repeat) charge(headerBytes);
      else headerBytes = 0;
      for (const cell of cells) {
        if (names) record(fields, cell);
        const index = tag ? cell[tag] : 0;
        if (!repeat) {
          const start = charge(0);
          emit(fields[key], cell[key]);
          if (tag) emit(fields[tag], index);
          headerBytes += charge(0) - start;
        }
        if (!Number.isInteger(index) || index < 0 || index >= arms.length) throw Error("WIT row tag");
        const active = arms[index];
        if (active !== null) emit(fields[active], cell[active]);
        if (skipped) charge(skipped[index]);
        else for (const name of names) {
          if (name !== active) charge(encode(fields[name], cell[name]).length);
        }
      }
      previous = cells;
    }
  };
}
