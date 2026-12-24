export function createKV(namespace) {
  return {
    async get(key) {
      if (!namespace) return {err: "missing settings binding"};
      return {ok: await namespace.get(key)};
    },
  };
}
