// Private frame for the packaged D1 service. The service has already
// validated every cell and filled the unused alternatives with defaults.
// Encode a name and kind once per column of each run of like-shaped rows.
// The codec still checks active values, text references and both budgets.
export function writeRows(type, rows, emit, charge) {
  const fields = type.fields.columns.args[0].fields;
  const word = {kind: "u32"};
  let previous, headerBytes;
  for (const {columns} of rows) {
    if (columns.length > 4096) throw Error("WIT list");
    const repeat = previous?.length === columns.length && columns.every(
      ({name, kind}, i) => previous[i].name === name && previous[i].kind === kind);
    emit(word, repeat ? 0xffffffff : columns.length);
    if (repeat) charge(headerBytes);
    else headerBytes = 0;
    for (const cell of columns) {
      const tag = cell.kind;
      if (!repeat) {
        const start = charge(0);
        emit(fields.name, cell.name);
        emit(fields.kind, tag);
        headerBytes += charge(0) - start;
      }
      // The public column includes s64, string and list<u8> on every arm.
      if (tag === 1) {
        emit(fields.integer, cell.integer);
        charge(8);
      } else if (tag === 2 || tag === 3) {
        charge(8);
        if (tag === 2) emit(fields.text, cell.text);
        else emit(fields.bytes, cell.bytes);
        charge(4);
      } else if (tag === 0 || tag === 4 || tag === 5) {
        charge(16);
      } else throw Error("D1 result kind");
    }
    previous = columns;
  }
}
