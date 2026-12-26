// Release modules receive a compiled module. Observe the imports before
// linking, and its counters before the first request enters the guest.
// Keep the async path observable when checking older releases.
export function observeInstances({imports, instance, frames}) {
  const {Instance, instantiate, Suspending} = WebAssembly;
  // A JSPI import is an opaque object. Capture its callable at construction
  // and preserve the suspension boundary when observing the WIT arguments.
  const handlers = new WeakMap();
  if (frames && Suspending) {
    WebAssembly.Suspending = new Proxy(Suspending, {
      construct(target, [fn]) {
        const value = new target(fn);
        handlers.set(value, fn);
        return value;
      },
    });
  }
  function observe(bindings) {
    imports?.(bindings);
    if (!frames) return;
    for (const operations of Object.values(bindings)) {
      for (const [name, inspect] of Object.entries(frames)) {
        if (!Object.hasOwn(operations, name)) continue;
        const pending = handlers.get(operations[name]);
        const invoke = pending ?? operations[name];
        function observed(p, size, ...args) {
          // A service reads its request before it can suspend. An optional
          // callback can measure those copies without counting a peer's work.
          const afterRead = inspect(p, size < 0 ? ~size : size, ...args);
          try {
            return invoke(p, size, ...args);
          } finally {
            if (typeof afterRead === "function") afterRead();
          }
        }
        operations[name] = pending ? new Suspending(observed) : observed;
      }
    }
  }
  WebAssembly.Instance = new Proxy(Instance, {
    construct(target, args, newTarget) {
      observe(args[1]);
      const value = Reflect.construct(target, args, newTarget);
      instance?.(value);
      return value;
    },
  });
  WebAssembly.instantiate = async (...args) => {
    observe(args[1]);
    const value = await instantiate(...args);
    instance?.(value.instance ?? value);
    return value;
  };
  return () => {
    if (frames && Suspending) WebAssembly.Suspending = Suspending;
    WebAssembly.Instance = Instance;
    WebAssembly.instantiate = instantiate;
  };
}
