import fs from 'node:fs';
import {dirname,join} from 'node:path';
import {fileURLToPath,pathToFileURL} from 'node:url';
import {regexpHost} from './regexp-host.mjs';
import {routeHost} from './routes-host.mjs';
import {createWorkerHandler} from './worker-runtime.mjs';
export async function loadApp(path=new URL('./dist/app/app.wasm',import.meta.url),bytecodePath=new URL('./dist/app/app.mrb',import.meta.url),options={}){
 const artifactRoot=dirname(dirname(bytecodePath instanceof URL?fileURLToPath(bytecodePath):bytecodePath));
 const backendPath=join(artifactRoot,'host/registry.mjs');
 const backends=options.backends??(fs.existsSync(join(artifactRoot,'host-resources.json'))?(await import(pathToFileURL(backendPath).href)).default:undefined);
 const module=await WebAssembly.compile(fs.readFileSync(path));
 if(WebAssembly.Module.exports(module).some(item=>item.name==='run_route'))throw Error('legacy stub build rejected');
 const bytecode=new Uint8Array(fs.readFileSync(bytecodePath));
 const registryPath=options.regexpPath??join(dirname(bytecodePath instanceof URL?fileURLToPath(bytecodePath):bytecodePath),'regexp.json');
 // Custom bytecode fixtures may intentionally have no static registry.
 const entries=fs.existsSync(registryPath)?JSON.parse(fs.readFileSync(registryPath,'utf8')):[];
 const runtimePath=join(dirname(registryPath),'regexp-runtime.json');
 const dynamic=fs.existsSync(runtimePath)&&JSON.parse(fs.readFileSync(runtimePath,'utf8')).dynamic;
 const matcher=dynamic?(await import('./regexp-dynamic-host.mjs')).dynamicRegexpHost(entries):(entries.length?regexpHost(entries):undefined);
 const routesPath=options.routesPath??join(dirname(bytecodePath instanceof URL?fileURLToPath(bytecodePath):bytecodePath),'routes.json');
 const routeMatch=fs.existsSync(routesPath)?routeHost(JSON.parse(fs.readFileSync(routesPath,'utf8'))):undefined;
 return createWorkerHandler(module,bytecode,{...options,backends,regexpMatch:options.regexpMatch??matcher,routeMatch:options.routeMatch??routeMatch});
}
