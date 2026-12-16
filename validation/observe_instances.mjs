// Release modules receive a compiled module. Observe the imports before
// linking, and its counters before the first request enters the guest.
// Keep the async path observable when checking older releases.
export function observeInstances({imports, instance}) {
  const {Instance, instantiate} = WebAssembly;
  WebAssembly.Instance = new Proxy(Instance, {
    construct(target, args, newTarget) {
      imports?.(args[1]);
      const value = Reflect.construct(target, args, newTarget);
      instance?.(value);
      return value;
    },
  });
  WebAssembly.instantiate = async (...args) => {
    imports?.(args[1]);
    const value = await instantiate(...args);
    instance?.(value.instance ?? value);
    return value;
  };
  return () => {
    WebAssembly.Instance = Instance;
    WebAssembly.instantiate = instantiate;
  };
}
