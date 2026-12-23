// WIT operations use the same wire codec for libraries and external services.
const encoder = new TextEncoder();

export function bindServices(imports, operations, jspi, transfers) {
  let suspending = false;
  for (const op of operations) {
    const {module: namespace, name, result} = op;
    const record = result.kind === "result";
    const params = record && {kind: "tuple", args: Object.values(op.params)};
    function resolve(providers) {
      const handler = providers?.[op.interface]?.[name];
      if (typeof handler !== "function") throw Error("missing Host operation " + op.interface + "." + name);
      return handler;
    }
    if (record) {
      const rows = op.interface === "d1" && name === "execute";
      const tree = op.interface === "json" && name === "generate-value";
      // Only external calls receive the fourth argument. The compiler
      // assigns each interface to exactly one set of providers.
      function dispatch(p, n, state, services) {
        const io = transfers.get(state);
        const handler = resolve(services === undefined ? io.libraries : services);
        return invoke(io, handler, params, result, tree, p, n, rows && io.rows);
      }
      if (jspi) suspending = true;
      (imports[namespace] ??= Object.create(null))[name] =
        jspi ? new WebAssembly.Suspending(dispatch) : dispatch;
      continue;
    }
    (imports[namespace] ??= Object.create(null))[name] = (...args) => {
      const handler = resolve(args.pop());
      const value = handler(...args);
      if (!Number.isFinite(value)) throw Error("native scalar Host result");
      if (result.kind === "s32" && (value | 0) !== value) throw Error("native scalar Host range");
      return value;
    };
  }
  return suspending;
}

function invoke({put, take, text, asyncHost}, handler, params, result, tree, p, n, rows) {
  const accepts = text && n < 0;
  if (accepts) n = ~n;
  const storage = text?.fields(p, n);
  const failure = result.args[1]?.kind === "record" && result.args[1];
  const fail = error => {
    // A rejected promise or malformed frame is not a declared guest error.
    if (failure) throw error;
    return [1, ...put(encoder.encode(String(error?.message ?? error)))];
  };
  function finish(value) {
    if (!value || Object.keys(value).length !== 1) throw Error("WIT result");
    if (Object.hasOwn(value, "err")) {
      if (failure) return [1, ...put(codec.encode(failure, value.err))];
      if (typeof value.err !== "string") throw Error("WIT error string");
      return fail(value.err);
    }
    if (!Object.hasOwn(value, "ok")) throw Error("WIT result tag");
    const target = accepts ? storage : undefined;
    return [0, ...put(codec.encode(result.args[0], value.ok, target, undefined, undefined, rows), target)];
  }
  try {
    // Only the packaged JSON encoder can borrow the complete frame.
    const useText = accepts && handler.withTextStorage;
    const borrow = tree && handler === defaults.json?.["generate-value"] && (!storage || useText);
    const args = codec.decode(params, take(p, n), storage, borrow);
    if (tree && storage && !useText) args[0] = values.inlineTree(args[0], storage);
    const value = useText ? handler.withTextStorage(storage, ...args) : handler(...args);
    if (value && typeof value.then === "function") {
      if (!asyncHost) { Promise.resolve(value).catch(() => {}); throw Error("JSPI required"); }
      return Promise.resolve(value).then(finish).catch(fail);
    }
    return finish(value);
  } catch (error) { return fail(error); }
}
