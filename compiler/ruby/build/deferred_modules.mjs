// Copy the exact deferred ESM dependency graph, resolving package exports at
// build time. Runtime imports are relative URLs; no node_modules is required.
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import formatter from '../../../toolchain/js-formatter/format.cjs';
import {fileURLToPath} from 'node:url';
const root=path.resolve(path.dirname(fileURLToPath(import.meta.url)),'..');
const runtimeRoot=path.resolve(root,'../../runtime/host');
const vendorRoot=path.resolve(root,'../../node_modules/.pnpm');
function branch(value){
  if(typeof value==='string')return value;
  if(!value||typeof value!=='object')throw Error('unsupported package export');
  if(Object.hasOwn(value,'import'))return branch(value.import);
  if(Object.hasOwn(value,'default'))return branch(value.default);
  throw Error('missing ESM package export');
}
function resolve(specifier,from){
  if(specifier.startsWith('.'))return fs.realpathSync(path.resolve(path.dirname(from),specifier));
  if(specifier.startsWith('/')||specifier.includes(':')||specifier.startsWith('#'))throw Error('external deferred module '+specifier);
  const parts=specifier.split('/'),name=parts.splice(0,specifier.startsWith('@')?2:1).join('/'),key=parts.length?'./'+parts.join('/') : '.';
  let directory=path.dirname(from);
  for(;;){
    const pkg=path.join(directory,'node_modules',name),json=path.join(pkg,'package.json');
    if(fs.existsSync(json)){
      const meta=JSON.parse(fs.readFileSync(json));
      const exports=meta.exports;
      const target=exports?(typeof exports==='string'?exports:(Object.keys(exports).some(k=>k.startsWith('.'))?exports[key]:key==='.'?exports:null)):(key==='.'?meta.module??meta.main:parts.join('/'));
      return fs.realpathSync(path.resolve(pkg,branch(target)));
    }
    const parent=path.dirname(directory);if(parent===directory)throw Error('unresolved deferred module '+specifier);directory=parent;
  }
}
function relativeModule(file){
  if(file.startsWith(root+path.sep))return path.relative(root,file);
  if(file.startsWith(runtimeRoot+path.sep))return 'runtime/host/'+path.relative(runtimeRoot,file);
  if(file.startsWith(vendorRoot+path.sep))return 'node_modules/.pnpm/'+path.relative(vendorRoot,file);
  throw Error('deferred module outside compiler, host runtime and workspace dependencies');
}
export function copyDeferredModules(entry,out){
  fs.mkdirSync(out,{recursive:true});
  const seen=new Map(),sources={},queue=[];
  function visit(file){
    file=fs.realpathSync(file);if(seen.has(file))return seen.get(file);
    const relative=relativeModule(file),json=path.extname(file)==='.json';
    const name=crypto.createHash('sha256').update(relative).digest('hex').slice(0,16)+(json?'.json':'.mjs');
    seen.set(file,name);queue.push(file);return name;
  }
  const name=visit(entry);
  for(let index=0;index<queue.length;index++){
    const file=queue[index],relative=relativeModule(file),name=seen.get(file),json=path.extname(file)==='.json';
    const source=fs.readFileSync(file,'utf8');
    sources[relative]=crypto.createHash('sha256').update(source).digest('hex');
    const output=json?source:formatter.transform(source,file,path.join(root,'build/module_paths_plugin.cjs'),{
      resolve:specifier=>'./'+visit(resolve(specifier,file))
    });
    fs.writeFileSync(path.join(out,name),output);
  }
  return {entry:name,files:[...seen.values()].sort(),sources};
}
