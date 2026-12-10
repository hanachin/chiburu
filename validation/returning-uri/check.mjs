const encoder = new TextEncoder();
const hex = bytes => Array.from(bytes, x => x.toString(16).padStart(2, "0")).join("");
const fromHex = text => Uint8Array.from(text.match(/../g) ?? [], x => Number.parseInt(x, 16));
const sort = object => Object.entries(object).sort(([a], [b]) => a.localeCompare(b));
function same(actual, expected, message) {
  if (JSON.stringify(actual) !== JSON.stringify(expected)) {
    throw Error(message + ": " + JSON.stringify({actual, expected}));
  }
}

export async function verify({cases, oracle, instantiateAOT, instantiateReturning, instantiateURI,
  primary, primaryReturning = primary, loadFullVM, loadTimeVM}) {
  same(cases.length, oracle.rows.length, "input count");
  const {seconds, nanoseconds} = oracle.timestamp ?? {seconds: "1793877600", nanoseconds: 123456000};
  const services = (writes, effects = []) => ({
    timestamp: {
      now() { effects.push("clock"); return {ok: {seconds: BigInt(seconds), nanoseconds}}; },
      "local-offset"() { effects.push("offset"); return {ok: 0}; },
      "local-dst"() { effects.push("dst"); return {ok: 0}; },
    },
    time: {
      now: () => Number(seconds) * 1000 + Math.floor(nanoseconds / 1e6),
      "local-epoch": (...parts) => Date.UTC(parts[0], parts[1] - 1, ...parts.slice(2)) / 1000,
      "local-offset": () => 0, "local-dst": () => 0,
    },
    stdio: {
      read: () => ({ok: new Uint8Array()}),
      write(bytes) { effects.push("write"); writes.push(hex(bytes)); return {ok: bytes.length}; },
    },
  });
  const invoke = async (app, row) => app.call(row.env, {
    body: row.body_hex === undefined ? encoder.encode(row.body ?? "") : fromHex(row.body_hex),
  });
  const outcome = reply => [reply.status, sort(reply.headers), hex(reply.body)];
  const mixed = options => instantiateReturning(primaryReturning, {loadTimeVM, ...options});
  let requestsWithVM = 0, requestsWithoutVM = 0, firstURI;
  const rows = [];
  for (const [i, row] of cases.entries()) {
    globalThis.gc?.();
    const expected = oracle.rows[i];
    same(row.name, expected.name, "case order");
    const vmWrites = [], aotWrites = [];
    const vmEffects = [], aotEffects = [];
    let loads = 0, timeLoads = 0;
    const [aot, returning] = await Promise.all([
      instantiateAOT(primary, {services: services(aotWrites, aotEffects)}),
      mixed({
        services: services(vmWrites, vmEffects),
        async loadFullVM() { loads++; return loadFullVM(); },
        ...(loadTimeVM && {async loadTimeVM() { timeLoads++; vmEffects.push("time-vm"); return loadTimeVM(); }}),
      }),
    ]);
    const [aotReply, reply] = await Promise.all([invoke(aot, row), invoke(returning, row)]);
    same(outcome(reply), [expected.status, sort(expected.headers), expected.body_hex], row.name);
    same(outcome(reply), outcome(aotReply), row.name + " AOT");
    same(vmWrites, aotWrites, row.name + " effects");
    same(vmEffects.filter(effect => effect !== "time-vm"), aotEffects, row.name + " effect order");
    if (loads > 1) throw Error("provider loaded twice in one request");
    if (loads) { requestsWithVM++; firstURI ??= row; } else requestsWithoutVM++;
    if (timeLoads) same(vmEffects, ["clock", "offset", "time-vm", "write"], row.name + " Time operation order");
    rows.push({name: row.name, vmLoads: loads, writes: vmWrites.length,
      ...(loadTimeVM && {timeVMLoads: timeLoads, ...(timeLoads && {effects: vmEffects})})});
  }
  same(rows[0].vmLoads, 0, "first AOT request load");
  if (!firstURI || requestsWithoutVM === 0) throw Error("expected both AOT-only and VM calls");

  let loads = 0;
  const concurrent = await mixed({
    services: services([]), async loadFullVM() { loads++; return loadFullVM(); },
  });
  const group = await Promise.all([cases[0], firstURI, cases[0], firstURI].map(row => invoke(concurrent, row)));
  same(outcome(group[0]), outcome(group[2]), "parallel AOT response");
  same(outcome(group[1]), outcome(group[3]), "parallel returning response");
  same(loads, 1, "shared module load under concurrency");

  // These inputs are accepted by the byte decoder and respectively exceed
  // the VM's cost budget and its Regexp input encoding.
  const boundedCases = [
    encoder.encode("unknown=" + "%20".repeat(1000) + "&min=3"),
    Uint8Array.from([...encoder.encode("unknown="), 255, ...encoder.encode("%20&min=3")]),
  ];
  for (const query of boundedCases) {
    let attempts = 0;
    const row = {env: {...firstURI.env, QUERY_STRING: query}};
    const [aot, returning] = await Promise.all([
      instantiateAOT(primary, {services: services([])}),
      mixed({services: services([]), async loadFullVM() { attempts++; return loadFullVM(); }}),
    ]);
    const [expected, actual] = await Promise.all([invoke(aot, row), invoke(returning, row)]);
    same(outcome(actual), outcome(expected), "byte decoder response");
    same(attempts, 0, "out-of-budget or invalid UTF-8 input must not load the VM");
  }

  const failedWrites = [];
  let attempts = 0;
  const recovery = await mixed({
    services: services(failedWrites), async loadFullVM() {
      if (++attempts === 1) throw Error("test URI VM load failure");
      return loadFullVM();
    },
  });
  const failed = await invoke(recovery, firstURI);
  same(failed.status, 500, "transport error is separate from invalid URI");
  same(attempts, 1, "no retry during a failed request");
  same(failedWrites.length, 1, "one error log");
  same(outcome(await invoke(recovery, firstURI)), outcome(group[1]), "explicit next request recovers");
  same(attempts, 2, "reload after failure");

  const decode = await instantiateURI(await loadFullVM(), {services: services([])});
  const examples = [
    ["x%2By+z", true, "782b79207a"], ["x%2By+z", false, "782b792b7a"], ["%FF", true, "ff"],
    ["%E6%97%A5", true, "e697a5"], ["%", true, null], ["%ZZ", false, null],
  ];
  for (const [input, form, expected] of examples) {
    const result = decode(encoder.encode(input), form);
    same(result.ok.valid ? hex(result.ok.output) : null, expected, "Ruby URI operation " + input);
  }
  const timeRequests = rows.filter(row => row.timeVMLoads);
  if (loadTimeVM) same(timeRequests.map(row => row.name), ["GET /items?min[]=2 (61)", "GET /items?min[x]=2 (62)"], "Time operation requests");
  return {requests: cases.length, requestsWithVM, requestsWithoutVM,
    ...(loadTimeVM && {requestsWithTimeVM: timeRequests.length,
      requestsWithoutAnyVM: rows.filter(row => !row.vmLoads && !row.timeVMLoads).length}),
    parallel: group.length,
    parallelVMLoads: loads, retriedRequests: attempts, byteDecoderCases: boundedCases.length, operationCases: examples.length, rows};
}
