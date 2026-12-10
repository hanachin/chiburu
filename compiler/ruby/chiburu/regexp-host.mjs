import {createRequire} from 'node:module';
import {readFileSync,existsSync} from 'node:fs';
import {dirname,join,resolve} from 'node:path';
import {createRegexpReader as createReader} from './regexp-host-core.mjs';
const require=createRequire(import.meta.url);
function loadParser(){
 const translatorPath=require.resolve('oniguruma-to-es');
 let directory=dirname(translatorPath),packagePath;
 while(true){
  for(const candidate of [join(directory,'oniguruma-parser','package.json'),join(directory,'node_modules','oniguruma-parser','package.json')]){
   if(existsSync(candidate)){packagePath=candidate;break;}
  }
  if(packagePath||dirname(directory)===directory)break;
  directory=dirname(directory);
 }
 if(!packagePath)throw Error('oniguruma-parser dependency unavailable');
 const metadata=JSON.parse(readFileSync(packagePath,'utf8'));
 const entry=metadata.exports?.['./parser']?.import;
 if(typeof entry!=='string')throw Error('oniguruma-parser public parser export unavailable');
 return require(resolve(dirname(packagePath),entry));
}
export const createRegexpReader=()=>createReader(()=>require('oniguruma-to-es').toRegExpDetails,loadParser);
