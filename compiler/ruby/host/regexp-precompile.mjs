// Build-time only. This imports the certified translator; the release never does.
import {toRegExpDetails,EmulatedRegExp} from 'oniguruma-to-es';
import {parse} from 'oniguruma-parser/parser';
import {createRegexpOperations} from './regexp-algorithms.mjs';
export function precompilePatterns(manifest){
 if(!manifest?.complete)throw Error('dynamic Regexp sources require the generic runtime');
 return manifest.patterns.map(row=>{
  const source=new TextDecoder('utf-8',{fatal:true,ignoreBOM:true}).decode(Buffer.from(row.source_hex,'hex'));
  // Keep the original Host decoder's BOM behavior, so do not silently accept a
  // source whose decoded value would differ at the actual WIT boundary.
  if(new TextDecoder('utf-8',{fatal:true}).decode(Buffer.from(row.source_hex,'hex'))!==source)throw Error('BOM Regexp source requires generic runtime');
  let details;
  const operations=createRegexpOperations(()=>((...args)=>(details=toRegExpDetails(...args))),()=>({parse}),()=>EmulatedRegExp);
  // Metadata compilation only; no subject is matched and no request is run.
  const metadata=operations.metadata(source,row.options);
  if(!details || Object.keys(details.options ?? {}).some(k=>!['hiddenCaptures','transfers'].includes(k)))
    throw Error('Regexp emulation requires generic runtime');
  // Entries avoid special object-literal keys such as a capture named
  // "__proto__" when the data is embedded into the release module.
  const [o,encoding,fixed,names,captures]=metadata;
  const entry=[source,row.options,details.pattern,details.flags,[o,encoding,fixed,names,Object.entries(captures)]];
  if(details.options){
    // The metadata audit has checked physical capture indices and their destinations.
    const transfers=(details.options.transfers ?? []).map(([to,from])=>[to,[...from].sort((a,b)=>a-b)]);
    entry.push([details.options.hiddenCaptures ?? [],transfers]);
  }
  return entry;
 });
}
