import {toRegExpDetails,EmulatedRegExp} from 'oniguruma-to-es';
import {parse} from 'oniguruma-parser/parser';
const decoder=new TextDecoder('utf-8',{fatal:true});
const LIMIT=1048576;
// Every byte maps to one UTF-16 unit; ASCII remains ASCII and high bytes
// remain non-ASCII. This is sufficient ONLY for the validated ASCII matcher.
const binaryDecoder=new TextDecoder('windows-1252');
const probe=binaryDecoder.decode(Uint8Array.from({length:256},(_,i)=>i));
if(probe.length!==256||[...probe].some((c,i)=>i<128?c.charCodeAt(0)!==i:c.charCodeAt(0)<128))throw Error('incompatible byte text decoder');
const byteText=bytes=>binaryDecoder.decode(bytes);
const sameBytes=(a,b)=>{if(a.length!==b.length)return false;for(let i=0;i<a.length;i++)if(a[i]!==b[i])return false;return true;};
// Reject outside the compiler's finite-language profile, including empty matches,
// captures, assertions, lookaround, backreferences, ranges and quantifiers.
function validateSource(source){
 const ast=parse(source,{rules:{captureGroup:false}});
 const visit=node=>{
  switch(node.type){
   case 'Regex':case 'Group':
    if(node.atomic||(node.type==='Group'&&node.flags))throw Error('unsupported bulk Regexp group');
    return Math.min(...node.body.map(visit));
   case 'Alternative':return node.body.reduce((n,x)=>n+visit(x),0);
   case 'Character':if(node.value>127)throw Error('bulk Regexp must match ASCII');return 1;
   case 'CharacterClass':
    if(node.negate||node.kind!=='union')throw Error('unsupported bulk Regexp class');
    node.body.forEach(visit);return 1;
   case 'CharacterSet':
    if(node.negate||!['digit','hex'].includes(node.kind))throw Error('unsupported bulk Regexp set');return 1;
   default:throw Error('unsupported bulk Regexp syntax: '+node.type);
  }
 };
 if(visit(ast)<=0)throw Error('bulk Regexp empty match');
}
export function createRegexpBulkService(){
 const patterns=new Map(),tables=[];let tableBytes=0;
 return {'replace-ascii-map':(source,options,replacements,input)=>{
  if(options!==0n&&options!==0)throw Error('unsupported bulk Regexp options');
  source=decoder.decode(source);
  let re=patterns.get(source);
  if(!re){
   if([...source].some(c=>c.codePointAt(0)>127))throw Error('bulk Regexp source must be ASCII');
   validateSource(source);
   const details=toRegExpDetails(source,{accuracy:'strict',target:'ES2024',global:true,avoidSubclass:false,rules:{captureGroup:false}});
   re=details.options?new EmulatedRegExp(details.pattern,details.flags,details.options):new RegExp(details.pattern,details.flags);
   if(patterns.size>=256)patterns.delete(patterns.keys().next().value);
   patterns.set(source,re);
  }
  let table;
  for(const cached of tables){
   if(cached.blocks.length===replacements.length&&cached.blocks.every((a,i)=>{
    const b=replacements[i];return a['key-width']===b['key-width']&&a['value-width']===b['value-width']&&sameBytes(a.keys,b.keys)&&sameBytes(a.values,b.values);
   })){table=cached.table;break;}
  }
  if(!table){
   table=new Map();table.expansion=1;let count=0,bytes=0;
   for(const block of replacements){
    const kw=block['key-width'],vw=block['value-width'],{keys,values}=block;
    if(!Number.isInteger(kw)||kw<1||kw>32||!Number.isInteger(vw)||vw<0||keys.length%kw||values.length!==keys.length/kw*vw)throw Error('invalid bulk replacement block');
    count+=keys.length/kw;bytes+=keys.length+values.length;
    if(count>4096)throw Error('bulk replacement item limit');
    const keyText=decoder.decode(keys);
    if(/[^\x00-\x7f]/.test(keyText))throw Error('bulk replacement keys must be ASCII');
    for(let at=0,j=0;at<keyText.length;at+=kw,j+=vw){
     const key=keyText.slice(at,at+kw);if(table.has(key))throw Error('duplicate bulk replacement key');
     table.set(key,values.slice(j,j+vw));table.expansion=Math.max(table.expansion,Math.ceil(vw/kw));
    }
   }
   if(tableBytes+bytes>1048576||tables.length>=8){tables.length=0;tableBytes=0;}
   tables.unshift({table,blocks:replacements.map(b=>({...b,keys:b.keys.slice(),values:b.values.slice()}))});tableBytes+=bytes;
  }
  const text=byteText(input);let at=0,size=0,low=-1,high=-1;
  re.lastIndex=0;let match=re.exec(text);
  if(!match)return {ok:{output:input,'last-match':null}};
  const factor=table.expansion;
  const output=new Uint8Array(Math.min(LIMIT-21,input.length*factor));
  const add=part=>{if(size+part.length>output.length)throw Error('bulk replacement output limit');output.set(part,size);size+=part.length;};
  do {
   if(match.length!==1||match[0].length===0)throw Error('invalid bulk Regexp match');
   const end=match.index+match[0].length;
   if(match.index>at)add(input.subarray(at,match.index));
   const replacement=table.get(match[0]);if(replacement?.length)add(replacement);
   low=match.index;high=end;at=end;
  }while((match=re.exec(text)));
  if(at<input.length)add(input.subarray(at));
  return {ok:{output:output.subarray(0,size),'last-match':{start:BigInt(low),end:BigInt(high)}}};
 }};
}
