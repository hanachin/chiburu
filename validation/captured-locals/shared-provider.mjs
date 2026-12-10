const pageBytes = 65536;
const sectionName = 'chiburu.capture.layout.v1';
function layoutBytes(module, length) {
  const sections = WebAssembly.Module.customSections(module, sectionName);
  if (sections.length !== 1 || sections[0].byteLength !== length) throw Error('invalid shared VM layout');
  return new Uint8Array(sections[0]);
}

// The caller owns page zero. Compilation may be cached across requests, memory may not.
export async function attachProvider(caller, memory, loadModule, importsFor) {
  const module = await loadModule();
  const owner = layoutBytes(caller, 32);
  const image = layoutBytes(module, 40);
  if (owner.some((b,i) => b !== image[i])) throw Error('incompatible shared provider');
  const info = new DataView(image.buffer, image.byteOffset);
  const pages = info.getUint32(32, true), maximum = info.getUint32(36, true);
  if (pages <= 1 || pages > maximum || maximum > 65536) throw Error('invalid deferred page count');
  const host = await importsFor(module);
  if (memory.buffer.byteLength !== pageBytes) throw Error('expected one AOT-owned page');
  memory.grow(pages - 1);
  const instance = await WebAssembly.instantiate(module, {...host, env:{...host.env,memory}});
  if (instance.exports.memory !== memory) throw Error('provider did not import caller memory');
  return instance.exports;
}
