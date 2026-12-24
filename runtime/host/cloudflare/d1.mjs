export function createCloudflareD1Service(databases = {}) {
  const empty = new Uint8Array();

  function parameter(value) {
    switch (value.kind) {
      case 0: return null;
      case 1: {
        const number = Number(value.text);
        if (!/^-?\d+$/.test(value.text) || !Number.isSafeInteger(number)) {
          throw new RangeError("D1 integer exceeds the JavaScript safe integer range");
        }
        return number;
      }
      case 2: {
        const number = Number(value.text);
        if (!Number.isFinite(number) || value.text.trim() === "") {
          throw new RangeError("D1 requires finite Float parameters");
        }
        return number;
      }
      case 3: return value.text;
      case 4: return value.bytes;
      case 5: return false;
      case 6: return true;
      default: throw new TypeError("Unsupported D1 parameter kind");
    }
  }

  function column(name, value) {
    const output = {name, kind: 0, integer: 0n, text: "", bytes: empty};
    if (value === null) return output;
    if (typeof value === "number") {
      if (!Number.isSafeInteger(value)) throw new RangeError("Unsupported D1 result number");
      return {...output, kind: 1, integer: BigInt(value)};
    }
    if (typeof value === "string") return {...output, kind: 2, text: value};
    if (typeof value === "boolean") return {...output, kind: value ? 5 : 4};
    if (value instanceof ArrayBuffer) value = new Uint8Array(value);
    if (Array.isArray(value) && value.every(byte => Number.isInteger(byte) && byte >= 0 && byte <= 255)) {
      value = Uint8Array.from(value);
    }
    if (value instanceof Uint8Array) return {...output, kind: 3, bytes: value};
    throw new TypeError("Unsupported D1 result cell");
  }

  function result(rows, meta = {}) {
    return {ok: {
      rows: rows.map(row => ({columns: Object.entries(row).map(([name, value]) => column(name, value))})),
      changes: BigInt(meta.changes ?? 0),
      "last-row-id": BigInt(meta.last_row_id ?? 0),
    }};
  }

  return {
    async execute(database, sql, params, action) {
      if (!Object.hasOwn(databases, database)) throw new Error("D1 binding missing: " + database);
      let statement = databases[database].prepare(sql);
      if (params.length) statement = statement.bind(...params.map(parameter));
      if (action === "first") {
        const row = await statement.first();
        return result(row === null ? [] : [row]);
      }
      if (action === "run") {
        const response = await statement.run();
        if (!response.success) throw new Error(response.error ?? "D1 execution failed");
        return result(response.results ?? [], response.meta);
      }
      throw new TypeError("Unsupported D1 action");
    },
  };
}
