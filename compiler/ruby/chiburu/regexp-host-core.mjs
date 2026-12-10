// The matching profile is inherited from the Rust Chiburu adapter.
const encoder=new TextEncoder(),decoder=new TextDecoder('utf-8',{fatal:true});
function asciiShorthand(source){
 let out='';
 const sets={d:'[0-9]',D:'[^0-9]',w:'[A-Za-z0-9_]',W:'[^A-Za-z0-9_]',s:'[\\t\\n\\v\\f\\r ]',S:'[^\\t\\n\\v\\f\\r ]'};
 for(let i=0;i<source.length;i++){
  if(source[i]!=='\\'){out+=source[i];continue;}
  const next=source[++i];if(next===undefined)throw Error('trailing escape');
  if(next==='b'||next==='B')throw Error('word boundary is not supported yet');
  out+=sets[next]??('\\'+next);
 }
 return out;
}
function namedCaptureMap(ast){
 const groups=Object.create(null);
 const visit=node=>{
  if(!node||typeof node!=='object')return;
  if(node.type==='CapturingGroup'&&typeof node.name==='string'){
   (groups[node.name]??=[]).push(node.number);
  }
  for(const value of Object.values(node))if(Array.isArray(value))value.forEach(visit);else if(value&&typeof value==='object')visit(value);
 };
 visit(ast);return groups;
}
function captureProfile(ast){
 const groups=[];
 const visit=node=>{
  if(!node||typeof node!=='object')return;
  if(node.type==='CapturingGroup')groups.push([node.number,node.name]);
  for(const value of Object.values(node))if(Array.isArray(value))value.forEach(visit);else if(value&&typeof value==='object')visit(value);
 };
 visit(ast);return groups;
}
function assertCaptureTranslation(parser,sourceAst,re){
 const sourceGroups=captureProfile(sourceAst);
 // The translated pattern is already compiled by the JS engine. The
 // translator may express anchors using lookbehind forms whose width is valid
 // for JavaScript but irrelevant to this AST-only capture-number audit.
 const translatedAst=parser(re.source,{skipLookbehindValidation:true,rules:{captureGroup:true}});
 const original=namedCaptureMap(sourceAst),translated=namedCaptureMap(translatedAst);
 if(!translationPreservesCaptures(original,translated,sourceGroups,captureProfile(translatedAst)))throw Error('Regexp named capture numbering changed during ES translation');
}
function containsUnicodeProperty(ast){
 let found=false;
 const visit=(node,parent)=>{
  if(!node||typeof node!=='object')return;
  if(node.type==='CharacterSet'&&(node.kind==='property'||(node.kind==='posix'&&parent?.type!=='CharacterClass')))found=true;
  for(const value of Object.values(node))if(Array.isArray(value))value.forEach(child=>visit(child,node));else if(value&&typeof value==='object')visit(value,node);
 };
 visit(ast,null);return found;
}
function hasActivePropertyEscape(source){
 for(let i=0;i<source.length-2;i++){
  if(source[i]!=='\\'||!/[pP]/.test(source[i+1])||source[i+2]!=='{')continue;
  let slashes=0;for(let j=i-1;j>=0&&source[j]==='\\';j--)slashes++;
  if(slashes%2===0)return true;
 }
 return false;
}
function hasAmbiguousAsciiPropertyInClass(source,ast){
 if(!hasActivePropertyEscape(source))return false;
 let found=false;
 const visit=(node,parent)=>{
  if(!node||typeof node!=='object')return;
  if(node.type==='CharacterSet'&&node.kind==='posix'&&node.value==='ascii'&&parent?.type==='CharacterClass')found=true;
  for(const value of Object.values(node))if(Array.isArray(value))value.forEach(child=>visit(child,node));else if(value&&typeof value==='object')visit(value,node);
 };
 visit(ast,null);return found;
}
function translationPreservesCaptures(sourceMap,targetMap,sourceGroups,targetGroups){
 if(sourceGroups.length!==targetGroups.length)return false;
 for(const [name,indices] of Object.entries(sourceMap)){
  const target=targetMap[name]??[];
  if(indices.length===1){if(target.length!==1||target[0]!==indices[0])return false;}
  else if(target.some(index=>!indices.includes(index)))return false;
 }
 return targetGroups.every(([index,name])=>!name||(sourceMap[name]??[]).includes(index));
}
export function createRegexpReader(loadTranslator,loadParser){
 const patterns=new Map();let translate,parser;
 const splitPatterns=new Map();
 const splitInteger=(value,label)=>{
  let result;
  if(typeof value==='bigint')result=value;
  else if(Number.isSafeInteger(value))result=BigInt(value);
  else throw Error(`invalid Regexp split ${label}`);
  if(result<-(1n<<60n)||result>((1n<<60n)-1n))throw Error(`invalid Regexp split ${label}`);
  return result;
 };
 const splitMode=(value,label,allowAsciiBinary=false)=>{
  const mode=Number(value);
  if(!Number.isInteger(mode)||![0,4,8].includes(mode))throw Error(`invalid Regexp split ${label} encoding`);
  if(mode===4&&!allowAsciiBinary)throw Error(`binary Regexp split ${label} is unsupported`);
  return mode;
 };
 const splitText=(value,mode,label)=>{
  const text=typeof value==='string'?value:decoder.decode(value);
  if(!text.isWellFormed())throw Error(`invalid Unicode Regexp split ${label}`);
  if(mode===8&&[...text].some(char=>char.codePointAt(0)>127))throw Error(`invalid US-ASCII Regexp split ${label}`);
  return text;
 };
 const splitPattern=(source,options)=>{
  const key=JSON.stringify([source,options]);let re=splitPatterns.get(key);
  if(re)return re;
  const ascii=[...source].every(char=>char.codePointAt(0)<128);
  if(!parser){const module=loadParser();parser=module.parse??module.default?.parse??module.default;}
  if(/\\x[0-9a-fA-F]{2}/.test(source))throw Error('unsupported Regexp byte escape encoding metadata');
  const flags=(options&1?'i':'')+(options&2?'x':'')+(options&4?'m':'');
  const normalized=asciiShorthand(source),originalAst=parser(normalized,{flags,rules:{captureGroup:false}});
  if(hasAmbiguousAsciiPropertyInClass(source,originalAst))throw Error('unsupported ambiguous POSIX/property class encoding metadata');
  const unicodeProperty=containsUnicodeProperty(originalAst);
  const hasNonAsciiCodePoint=(()=>{let found=false;const visit=node=>{if(!node||typeof node!=='object')return;if(node.type==='Character'&&node.value>127)found=true;for(const value of Object.values(node))if(Array.isArray(value))value.forEach(visit);else if(value&&typeof value==='object')visit(value);};visit(originalAst);return found;})();
  if((options&32)&&!ascii)throw Error('RegexpError: non-ASCII source with noencoding');
  if((options&32)&&hasNonAsciiCodePoint&&/\\u/.test(source))throw Error('RegexpError: Unicode escape with noencoding');
  if((options&32)&&unicodeProperty)throw Error('unsupported Regexp noencoding Unicode property');
  let effectiveOptions=options;
  if(!(effectiveOptions&16)&&(!ascii||hasNonAsciiCodePoint||unicodeProperty))effectiveOptions|=16;
  const effectiveFlags=(effectiveOptions&1?'i':'')+(effectiveOptions&2?'x':'')+(effectiveOptions&4?'m':'');
  translate??=loadTranslator();
  const details=translate(asciiShorthand(source),{flags:effectiveFlags,accuracy:'strict',target:'ES2024',hasIndices:true,global:true,avoidSubclass:true,rules:{captureGroup:false}});
  if(details.options)throw Error('runtime RegExp emulation is unsupported');
  const splitFlagSet=new Set(`${details.flags||''}dg`);
  if(!splitFlagSet.has('v'))splitFlagSet.add('u');
  const translatedFlags=[...splitFlagSet].join('');
  re=new RegExp(details.pattern,translatedFlags);
  assertCaptureTranslation(parser,originalAst,re);
  splitPatterns.set(key,re);return re;
 };
 return (url,payload)=>{
  if(!Array.isArray(payload))throw Error('invalid Regexp request');
  if(url==='regexp://metadata'){
   if(payload.length!==2)throw Error('invalid Regexp metadata request');
   let [source,options]=payload;source=typeof source==='string'?source:decoder.decode(source);options=Number(options);
   if(!source.isWellFormed())throw Error('invalid Unicode string');
   if(!Number.isInteger(options)||options<0||(options&~55)!==0||((options&16)!==0&&(options&32)!==0))throw Error('unsupported Regexp options');
   const ascii=[...source].every(char=>char.codePointAt(0)<128);
   if(!parser){const module=loadParser();parser=module.parse??module.default?.parse??module.default;}
   if(/\\x[0-9a-fA-F]{2}/.test(source))throw Error('unsupported Regexp byte escape encoding metadata');
   const parse=parser,normalized=asciiShorthand(source);
   const originalAst=parse(normalized,{flags:(options&1?'i':'')+(options&2?'x':'')+(options&4?'m':''),rules:{captureGroup:false}});
   if(hasAmbiguousAsciiPropertyInClass(source,originalAst))throw Error('unsupported ambiguous POSIX/property class encoding metadata');
   const unicodeProperty=containsUnicodeProperty(originalAst);
   const hasNonAsciiCodePoint=(()=>{let found=false;const visit=node=>{if(!node||typeof node!=='object')return;if(node.type==='Character'&&node.value>127)found=true;for(const value of Object.values(node))if(Array.isArray(value))value.forEach(visit);else if(value&&typeof value==='object')visit(value);};visit(originalAst);return found;})();
   if((options&32)&&!ascii)throw Error('RegexpError: non-ASCII source with noencoding');
   if((options&32)&&hasNonAsciiCodePoint&&/\\u/.test(source))throw Error('RegexpError: Unicode escape with noencoding');
   if((options&32)&&unicodeProperty)throw Error('unsupported Regexp noencoding Unicode property');
   if(!(options&16)&&(!ascii || hasNonAsciiCodePoint || unicodeProperty))options|=16;
   const flags=(options&1?'i':'')+(options&2?'x':'')+(options&4?'m':'');
   const key=JSON.stringify([source,options]);let re=patterns.get(key);
   if(!re){
    translate??=loadTranslator();
    const normalized=asciiShorthand(source);
    const details=translate(normalized,{flags,accuracy:'strict',target:'ES2024',hasIndices:true,global:true,avoidSubclass:true,rules:{captureGroup:false}});
    if(details.options)throw Error('runtime RegExp emulation is unsupported');
    re=new RegExp(details.pattern,details.flags);patterns.set(key,re);
   }
   {
    const original=namedCaptureMap(originalAst);
    assertCaptureTranslation(parse,originalAst,re);
    const names=Object.keys(original),encoding=(options&32)?((options&16)?'BINARY':'US_ASCII'):(options&16)?'UTF_8':'US_ASCII';
    return [options,encoding,(options&16)!==0,names,original];
   }
  }
  if(url==='regexp://split'||url==='regexp://split/data'){
   const includeMatchData=url==='regexp://split/data';
   if(payload.length!==6)throw Error('invalid Regexp split request');
   let [source,options,input,limit,sourceEncoding,inputEncoding]=payload;
   sourceEncoding=splitMode(sourceEncoding,'source',true);inputEncoding=splitMode(inputEncoding,'subject');
   source=splitText(source,sourceEncoding,'source');input=splitText(input,inputEncoding,'subject');
   options=splitInteger(options,'options');limit=splitInteger(limit,'limit');
   if(options<0n||options>55n||(options&~55n)!==0n||((options&16n)!==0n&&(options&32n)!==0n))throw Error('unsupported Regexp options');
   const optionBits=Number(options);
   if(sourceEncoding===4&&(optionBits&32)===0)throw Error('binary Regexp source is unsupported');
   if(input.length===0)return includeMatchData?[[],null]:[];
   if(limit===1n)return includeMatchData?[[input],null]:[input];
   if(optionBits&32){
    const asciiOnly=value=>[...value].every(char=>char.codePointAt(0)<128);
    if(!asciiOnly(source)||!asciiOnly(input))throw Error('unsupported non-ASCII Regexp noencoding split');
   }
   const re=splitPattern(source,optionBits),output=[],limitEnabled=limit>0n;
   const add=value=>{if(output.length>=4096)throw Error('guest array count');output.push(value);};
   const boundaries=new Set([0]),byteOffsets=new Map([[0,0]]);
   let unit=0,byte=0;
   for(const char of input){unit+=char.length;byte+=encoder.encode(char).length;boundaries.add(unit);byteOffsets.set(unit,byte);}
   let fieldStart=0,searchIndex=0,fieldCount=0,limitMatch=null;
   while(searchIndex<=input.length){
    re.lastIndex=searchIndex;
    const found=re.exec(input);if(!found)break;
    const span=found.indices&&found.indices[0];
    if(!span)throw Error('Regexp split translator omitted match indices');
    const [start,end]=span;
    if(!boundaries.has(start)||!boundaries.has(end))throw Error('Regexp split match is inside a Unicode character');
    if(start===fieldStart&&end===start){
     searchIndex=start>=input.length?input.length+1:(input.codePointAt(start)>0xffff?start+2:start+1);
     continue;
    }
    add(input.slice(fieldStart,start));fieldCount++;
    for(let i=1;i<found.indices.length;i++){
     const capture=found.indices[i];
     if(!capture)continue;
     if(!boundaries.has(capture[0])||!boundaries.has(capture[1]))throw Error('Regexp split capture is inside a Unicode character');
     add(input.slice(capture[0],capture[1]));
    }
    fieldStart=end;
    if(limitEnabled&&BigInt(fieldCount)>=limit-1n){
     limitMatch=found.indices.map(pair=>pair?pair.map(at=>{if(!byteOffsets.has(at))throw Error('Regexp split match is inside a Unicode character');return byteOffsets.get(at);}):null);
     break;
    }
    searchIndex=end===start?(start>=input.length?input.length+1:(input.codePointAt(start)>0xffff?start+2:start+1)):end;
   }
   add(input.slice(fieldStart));
   if(limit===0n)while(output.length&&output[output.length-1]==='')output.pop();
   return includeMatchData?[output,limitMatch]:output;
  }
  if(payload.length!==4)throw Error('invalid Regexp request');
  let [source,options,input,start]=payload;
  source=typeof source==='string'?source:decoder.decode(source);
  input=typeof input==='string'?input:decoder.decode(input);
  options=Number(options);start=Number(start);
  if(!source.isWellFormed()||!input.isWellFormed())throw Error('invalid Unicode string');
  if(!Number.isInteger(options)||options<0||(options&~55)!==0||((options&16)!==0&&(options&32)!==0))throw Error('unsupported Regexp options');
  if(!Number.isInteger(start))throw Error('invalid Regexp offset');
  const key=JSON.stringify([source,options]);let re=patterns.get(key);
  if(!re){
   translate??=loadTranslator();
   const flags=(options&1?'i':'')+(options&2?'x':'')+(options&4?'m':'');
   const details=translate(asciiShorthand(source),{flags,accuracy:'strict',target:'ES2024',hasIndices:true,global:true,avoidSubclass:true,rules:{captureGroup:false}});
   if(details.options)throw Error('runtime RegExp emulation is unsupported');
   re=new RegExp(details.pattern,details.flags);patterns.set(key,re);
  }
  if(url==='regexp://match'){
   const chars=[...input];if(start<0)start+=chars.length;
   if(start<0||start>chars.length)return false;
   re.lastIndex=chars.slice(0,start).join('').length;return re.test(input);
  }
  if(url!=='regexp://match/data')throw Error('unsupported Regexp request');
  let byte=0,unit=0;const offsets=new Map([[0,0]]);
  for(const cp of input){byte+=encoder.encode(cp).length;unit+=cp.length;offsets.set(unit,byte);}
  if(start<0||start>byte)return null;
  const index=[...offsets].find(([,offset])=>offset===start)?.[0];
  if(index===undefined)throw Error('offset is inside a UTF-8 character');
  re.lastIndex=index;const found=re.exec(input);if(!found)return null;
  return found.indices.map(pair=>pair?pair.map(at=>{if(!offsets.has(at))throw Error('match splits a Unicode character');return offsets.get(at);}):null);
 };
}
