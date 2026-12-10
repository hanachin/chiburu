// The image is immutable on disk. Each request reserves its own aligned address range.
export const imageInterface = 'chiburu:image/v1';
export function linkImage(module, owner, expectedDigest) {
  const sections = WebAssembly.Module.customSections(module,'chiburu.image.v1');
  if (!sections.length) return undefined;
  if (sections.length !== 1 || sections[0].byteLength !== 40) throw Error('Invalid VM image metadata');
  const view = new DataView(sections[0]);
  const pages = view.getUint32(0,true), maximum = view.getUint32(4,true);
  if (!pages || pages > maximum || maximum > 1024) throw Error('Invalid VM image size');
  if (expectedDigest) {
    const digest = Array.from(new Uint8Array(sections[0],8),n=>n.toString(16).padStart(2,'0')).join('');
    if (digest !== expectedDigest) throw Error('VM image identity mismatch');
  }
  let memory, base = 0, alloc;
  const methods = {};
  if (WebAssembly.Module.imports(module).some(imp => imp.module === imageInterface && imp.name === 'call-string-method')) {
    const call = owner?.__chiburu_aot_string_method;
    if (typeof call !== 'function') throw Error('VM image needs its AOT String methods');
    methods['call-string-method'] = call;
  }
  if (owner) {
    memory = owner.memory;
    alloc = owner.alloc_input;
    // Never move live data. Reserve from the very same allocator used after returning.
    const cursor = alloc(0) >>> 0;
    base = Math.max(65536, Math.ceil(cursor / 65536) * 65536);
    if ((alloc(base-cursor + pages*65536) >>> 0) !== cursor) throw Error('VM image reservation changed');
  } else {
    memory = new WebAssembly.Memory({initial:pages,maximum});
    alloc = () => {throw Error('unexpected shared allocation');};
  }
  return {base,imports:{memory,base,alloc,...methods}};
}
