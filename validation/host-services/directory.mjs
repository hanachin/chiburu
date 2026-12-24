export function createDirectory(directory) {
  return {
    async search(query) { return {ok: await directory.search(query)}; },
    async messages(query) { return {ok: await directory.messages(query)}; },
  };
}
