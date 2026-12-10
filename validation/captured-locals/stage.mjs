import fs from 'node:fs';
import path from 'node:path';
import {fileURLToPath, pathToFileURL} from 'node:url';
const [source, out] = process.argv.slice(2);
const {copyDeferredModules} = await import(pathToFileURL(path.join(source,'build/deferred_modules.mjs')));
const runtime = path.join(source,'host');
copyDeferredModules(path.join(runtime,'uri-runtime.mjs'),path.join(out,'vm'));
fs.copyFileSync(path.join(runtime,'generated/application.json'),path.join(out,'application.json'));
for (const name of ['bridge.mjs','verify.mjs','node.mjs','worker.mjs','shared-runtime.mjs','shared-provider.mjs','shared-verify.mjs','shared-node.mjs','shared-worker.mjs']) {
  fs.copyFileSync(fileURLToPath(new URL(name,import.meta.url)),path.join(out,name));
}
