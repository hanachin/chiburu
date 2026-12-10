const maxBytes = 1 << 20;
const validMode = mode => mode === 0 || mode === 4 || mode === 8;
const failed = [1, 0, 0, 0];

function read(memory, p, n) {
  p >>>= 0;
  n >>>= 0;
  if (n > maxBytes || p > memory.buffer.byteLength || n > memory.buffer.byteLength - p) {
    throw new RangeError("Invalid returning ABI buffer");
  }
  return new Uint8Array(memory.buffer, p, n).slice();
}

function copy(memory, alloc, bytes) {
  const p = alloc(bytes.length) >>> 0;
  new Uint8Array(memory.buffer, p, bytes.length).set(bytes);
  return p;
}

export async function instantiateReturning(wasm, manifest, {loadProvider, write} = {}) {
  if (manifest.schema !== "returning-operation-aot-v1" || manifest.returning_encoding_abi !== 1 ||
      manifest.request_replay !== false || manifest.entry_fallback !== false ||
      !/^[0-9a-f]{64}$/.test(manifest.prepared_sha256) || !Array.isArray(manifest.dynamic_sites)) {
    throw new TypeError("Invalid returning-operation manifest");
  }
  const module = wasm instanceof WebAssembly.Module ? wasm : await WebAssembly.compile(wasm);
  const imports = WebAssembly.Module.imports(module);
  const hasImport = name => imports.some(imp => imp.module === "dynamic" && imp.name === name);
  const strings = hasImport("call_encoded");
  const arrays = hasImport("array_call");
  const dynamic = strings || arrays;
  const sites = new Set(manifest.dynamic_sites);
  const arraySites = new Map(Object.entries(manifest.array_sites ?? {}).map(([id, name]) => [Number(id), name]));
  if ([...arraySites.keys()].some(id => !sites.has(id)) || arrays !== (arraySites.size > 0) ||
      strings !== (sites.size > arraySites.size)) throw new TypeError("Returning site manifest mismatch");
  const rescueSite = manifest.rescue_site?.site;
  if (manifest.rescue_site && (!sites.has(rescueSite) || arraySites.has(rescueSite))) {
    throw new TypeError("Returning rescue site mismatch");
  }
  if (dynamic && (typeof WebAssembly.Suspending !== "function" || typeof WebAssembly.promising !== "function")) {
    throw new TypeError("Returning operations require WebAssembly JSPI");
  }
  const token = manifest.prepared_sha256.slice(0, 32).match(/.{8}/g).map(word => Number.parseInt(word, 16));

  return {
    async callBytes(request) {
      if (!(request instanceof Uint8Array)) throw new TypeError("Expected serialized request bytes");
      if (request.length > maxBytes) return {status: 1, bytes: new Uint8Array()};
      let primary;
      let provider;
      const hostWrite = (p, n) => {
        if (typeof write !== "function") return 1;
        try {
          const result = write(read(primary.memory, p, n));
          return result === undefined || result === 0 ? 0 : 1;
        } catch {
          return 1;
        }
      };
      async function attach() {
        if (provider) return;
        const loaded = await loadProvider(primary);
        const candidate = loaded instanceof WebAssembly.Instance ? loaded.exports : loaded;
        const identity = candidate.__chiburu_provider_token();
        if (!(candidate.memory instanceof WebAssembly.Memory) ||
            !Array.isArray(identity) || identity.length !== token.length ||
            !token.every((word, i) => word === (identity[i] >>> 0))) {
          throw new TypeError("Returning provider identity mismatch");
        }
        provider = candidate;
      }
      async function arrayCall(site, handle, arg) {
        if (!arraySites.has(site)) return 2n;
        try {
          await attach();
          const base = provider.__chiburu_image_base?.value;
          const memory = primary.memory;
          if (!(base > 0) || provider.memory !== memory) return 2n;
          let view = new DataView(memory.buffer);
          let ref = view.getUint32(handle, true);
          if (!ref) {
            const n = view.getUint32(handle + 8, true);
            const src = view.getUint32(handle + 12, true);
            if (n > 4096 || src + n * 8 > memory.buffer.byteLength) return 2n;
            const [pointer, payload] = provider.returning_array_new(site, n);
            ref = pointer >>> 0;
            const dest = base + (payload >>> 0);
            if (!ref || base + ref + 44 > memory.buffer.byteLength || dest + n * 8 > memory.buffer.byteLength) return 2n;
            new Uint8Array(memory.buffer).copyWithin(dest, src, src + n * 8);
            // Allocation may grow memory and detach the earlier view.
            view = new DataView(memory.buffer);
            view.setUint32(handle + 4, base, true);
            view.setUint32(handle, ref, true);
          }
          if (arraySites.get(site) === "open") return BigInt(ref);
          const [status, result] = provider.returning_array_call(site, ref, arg);
          if (status !== 0) return 2n;
          const name = arraySites.get(site);
          if (name === "pop" || name === "shift") return result === 0n || (result & 7n) === 1n ? result : 2n;
          return result === BigInt(ref) ? result : 2n;
        } catch (error) {
          if (error instanceof WebAssembly.RuntimeError) throw error;
          return 2n;
        }
      }
      const call = async (site, rp, rn, re, sp, sn, se) => {
        if (!sites.has(site) || arraySites.has(site) || !validMode(re) || !validMode(se)) return failed;
        let receiverPointer, selectorPointer;
        try {
          await attach();
          if (typeof provider.dynamic_invoke_encoded !== "function") return failed;
          const {memory, alloc_input: alloc} = provider;
          const base = provider.__chiburu_image_base?.value ?? 0;
          const shared = memory === primary.memory && base > 0;
          const transfer = (p,n) => {
            if (!shared) return copy(memory,alloc,read(primary.memory,p,n));
            p >>>= 0; n >>>= 0;
            if (n > maxBytes || p+n > memory.buffer.byteLength) throw new RangeError("Invalid AOT slice");
            const relative = alloc(n) >>> 0;
            if (base+relative+n > memory.buffer.byteLength) throw new RangeError("Invalid VM allocation");
            new Uint8Array(memory.buffer).copyWithin(base+relative,p,p+n);
            return relative;
          };
          receiverPointer = transfer(rp,rn);
          selectorPointer = sp ? transfer(sp,sn) : 0;
        } catch {
          return failed;
        }
        // Preserve VM traps at the operation boundary, just as at its Rack entry.
        let reply;
        try {
          reply = provider.dynamic_invoke_encoded(site, receiverPointer, rn, re, selectorPointer, sn, se);
        } catch (error) {
          if (error instanceof WebAssembly.RuntimeError) throw error;
          return failed;
        }
        try {
          const [status, p, n, mode] = reply;
          if (status === 2) return [2, 0, 0, 0];
          if ((status !== 0 && !(status === 3 && site === rescueSite)) || !validMode(mode)) return failed;
          const base = provider.__chiburu_image_base?.value ?? 0;
          if (provider.memory === primary.memory && base > 0) {
            const absolute = base + (p >>> 0);
            if ((n >>> 0) > maxBytes || absolute+(n >>> 0) > primary.memory.buffer.byteLength) return failed;
            return [status, absolute, n, mode];
          }
          const result = read(provider.memory, p, n);
          return [status, copy(primary.memory, primary.alloc_input, result), result.length, mode];
        } catch {
          return failed;
        }
      };
      const bindings = {host: {write: hostWrite}};
      if (dynamic) bindings.dynamic = {};
      if (strings) bindings.dynamic.call_encoded = new WebAssembly.Suspending(call);
      if (arrays) bindings.dynamic.array_call = new WebAssembly.Suspending(arrayCall);
      const instance = await WebAssembly.instantiate(module, bindings);
      primary = instance.exports;
      const enter = dynamic ? WebAssembly.promising(primary.wit_call) : primary.wit_call;
      const p = copy(primary.memory, primary.alloc_input, request);
      const [status, result, n] = await enter(p, request.length);
      return {status, bytes: status ? new Uint8Array() : read(primary.memory, result, n)};
    },
  };
}
