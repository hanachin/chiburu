// Build-time only. The Worker imports the resulting native patterns.
const {toRegExpDetails}=require('oniguruma-to-es');
function asciiShorthand(source){
 let out='';
 const sets={d:'[0-9]',D:'[^0-9]',w:'[A-Za-z0-9_]',W:'[^A-Za-z0-9_]',s:'[\\t\\n\\v\\f\\r ]',S:'[^\\t\\n\\v\\f\\r ]'};
 for(let i=0;i<source.length;i++){
  if(source[i]!=='\\'){out+=source[i];continue;}
  const next=source[++i];
  if(next===undefined)throw Error('trailing escape');
  // Boundaries need a separate ASCII-word translation; reject until implemented.
  if(next==='b'||next==='B')throw Error('word boundary is not supported yet');
  out+=sets[next]??('\\'+next);
 }
 return out;
}
function compile(entries){
 return entries.map(({source,flags='' },id)=>{
  if(!/^[imx]*$/.test(flags))throw Error('unsupported Regexp flags: '+flags);
  const result=toRegExpDetails(asciiShorthand(source),{flags,accuracy:'strict',target:'ES2024',hasIndices:true,global:true,avoidSubclass:true});
  if(result.options)throw Error('runtime RegExp emulation is unsupported');
  return {id,source,flags,pattern:result.pattern,jsFlags:result.flags};
 });
}
module.exports={compile};
