const hex = bytes => Array.from(bytes, byte => byte.toString(16).padStart(2, "0")).join("");
const decodeHex = text => Uint8Array.from(text.match(/../g) ?? [], byte => Number.parseInt(byte, 16));
const decoder = new TextDecoder();

function same(actual, expected, label) {
  if (JSON.stringify(actual) !== JSON.stringify(expected)) {
    throw new Error(label + " expected " + JSON.stringify(expected) + " got " + JSON.stringify(actual));
  }
}

export async function verify({instantiate, primary, provider, cases, release}) {
  same(release.execution_backend, "aot-with-vm", "backend");
  same(release.returning_operations.map(row => row.operation), ["returning-string.swapcase"], "operation");
  same(release.entry_fallback, false, "entry fallback");
  same(release.request_replay, false, "request replay");
  same(WebAssembly.Module.exports(provider).some(item => item.name === "wit_call"), false, "Rack VM export");
  const serve = writes => ({stdio: {
    read() { throw new Error("unexpected read"); },
    write(bytes) { writes.push(decoder.decode(bytes)); return {ok: bytes.length}; },
  }});
  const env = row => ({
    ...(row.input === null ? {} : {PATH_INFO: decodeHex(row.input)}),
    ...(row.utf8 ? {HTTP_X_UTF8: "yes"} : {}),
  });
  const checkReply = (response, row) => {
    same(response.status, row.status, row.name + " status");
    same(response.headers, row.headers, row.name + " headers");
    same(hex(response.body), row.body, row.name + " body");
  };
  const reports = [];
  for (const row of cases) {
    const writes = [];
    let loads = 0;
    const app = await instantiate(primary, {
      services: serve(writes),
      loadStringVM() { loads++; return provider; },
    });
    same(loads, 0, "startup load");
    checkReply(await app.call(env(row)), row);
    same(loads, row.loads, row.name + " VM loads");
    same(writes, row.writes, row.name + " effects");
    reports.push({name: row.name, status: row.status, writes, loads});
  }
  let parallelLoads = 0;
  const writes = [];
  const app = await instantiate(primary, {
    services: serve(writes),
    loadStringVM() { parallelLoads++; return provider; },
  });
  const replies = await Promise.all(cases.map(row => app.call(env(row))));
  replies.forEach((reply, i) => checkReply(reply, cases[i]));
  same(parallelLoads, 1, "concurrent module loads");
  same(writes.sort(), cases.flatMap(row => row.writes).sort(), "concurrent effects");

  const firstVM = cases.find(row => row.name === "VM binary");
  let attempts = 0;
  writes.length = 0;
  const recover = await instantiate(primary, {
    services: serve(writes),
    loadStringVM() {
      if (++attempts === 1) throw new Error("fixture operation load failure");
      return provider;
    },
  });
  let rejected = false;
  try { await recover.call(env(firstVM)); } catch { rejected = true; }
  same(rejected, true, "provider load failure escaped ArgumentError rescue");
  same(attempts, 1, "failed request attempts");
  same(writes, ["before", "after"], "failed request effects");
  writes.length = 0;
  checkReply(await recover.call(env(firstVM)), firstVM);
  same(attempts, 2, "module retried on next request");
  same(writes, ["before", "after"], "next request effects");
  return {reports, parallelLoads, loadFailureAttempts: attempts};
}
