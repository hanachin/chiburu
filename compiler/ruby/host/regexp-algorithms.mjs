// The matching profile is inherited from the Rust Chiburu adapter.
const encoder=new TextEncoder(),decoder=new TextDecoder('utf-8',{fatal:true});
function asciiShorthand(source){
 let out='';
 const sets={d:'[0-9]',D:'[^0-9]',w:'[A-Za-z0-9_]',W:'[^A-Za-z0-9_]',s:'[\\t\\n\\v\\f\\r ]',S:'[^\\t\\n\\v\\f\\r ]'};
 for(let i=0;i<source.length;i++){
  if(source[i]!=='\\'){out+=source[i];continue;}
  const next=source[++i];if(next===undefined)throw Error('trailing escape');
  // Ruby accepts braced Unicode scalars (including lists). The
  // translator uses Oniguruma's hexadecimal spelling for the same atoms.
  // Consume whole escapes so a literal backslash stays literal.
  if(next==='u'&&source[i+1]==='{'){
   const end=source.indexOf('}',i+2);
   const points=source.slice(i+2,end).trim().split(/[ \t]+/);
   if(end<0||points.some(point=>!/^[0-9a-fA-F]{1,6}$/.test(point)
     ||parseInt(point,16)>0x10ffff||(parseInt(point,16)&0xfffff800)===0xd800))
     throw Error('RegexpError: invalid Unicode escape');
   for(const point of points)out+='\\x{'+point+'}';
   i=end;continue;
  }
  // Oniguruma word boundaries are Unicode-aware, unlike Ruby's ASCII \w.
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
// Audit capture declarations, not JS-only group identifiers or character-set syntax.
// The actual pattern has already been validated by the native JS constructor.
function captureAuditPattern(re){
 const source=re.source,names=new Map(),reverse=new Map();let output='';
 for(let i=0;i<source.length;){
  if(source[i]==='['){
   let depth=1;i++;
   while(i<source.length&&depth){
    if(source[i]==='\\'){i+=2;continue;}
    if(source[i]==='['&&re.unicodeSets)depth++;
    if(source[i]===']')depth--;
    i++;
   }
   if(depth)throw Error('invalid compiled Regexp character class');
   output+='[a]';continue;
  }
  if(source[i]==='\\'){
   if(source.startsWith('\\k<',i)){
    const end=source.indexOf('>',i+3);if(end<0)throw Error('invalid compiled Regexp backreference');
    output+='(?:)';i=end+1;continue;
   }
   output+=source.slice(i,i+2);i+=2;continue;
  }
  if(source.startsWith('(?<',i)&&!['=','!'].includes(source[i+3])){
   const end=source.indexOf('>',i+3);if(end<0)throw Error('invalid compiled Regexp group');
   const name=source.slice(i+3,end);
   if(!names.has(name)){const safe=`CHIBURU_CAPTURE_${names.size}`;names.set(name,safe);reverse.set(safe,name);}
   output+='(?<'+names.get(name)+'>';i=end+1;continue;
  }
  output+=source[i++];
 }
 return {pattern:output,names:reverse};
}
function assertCaptureTranslation(parser,sourceAst,re){
 const sourceGroups=captureProfile(sourceAst);
 // The translated pattern is already compiled by the JS engine. The
 // translator may express anchors using lookbehind forms whose width is valid
 // for JavaScript but irrelevant to this AST-only capture-number audit.
 const audit=captureAuditPattern(re);
 const translatedAst=parser(audit.pattern,{skipBackrefValidation:true,skipLookbehindValidation:true,rules:{captureGroup:true}});
 const original=namedCaptureMap(sourceAst);
 let targetGroups=captureProfile(translatedAst).map(([n,name])=>[n,audit.names.get(name)??name]);
 const hidden=re.rawOptions?.hiddenCaptures??[],transfers=re.rawOptions?.transfers??[];
 const indices=new Set(hidden),transferred=new Set();
 if(indices.size!==hidden.length||hidden.some(n=>!Number.isInteger(n)||n<1||n>targetGroups.length)||targetGroups.some(([n,name])=>indices.has(n)&&name))throw Error('invalid hidden Regexp capture projection');
 for(const [to,from] of transfers){
  if(!Number.isInteger(to)||to<1||to>targetGroups.length||indices.has(to)||!Array.isArray(from))throw Error('invalid Regexp capture transfer');
  for(const n of from){
   if(!Number.isInteger(n)||n<=to||n>targetGroups.length||!indices.has(n)||transferred.has(n))throw Error('invalid Regexp capture transfer');
   transferred.add(n);
  }
 }
 const aliases=new Map();
 const visit=node=>{
  if(!node||typeof node!=='object')return;
  const name=node.type==='CapturingGroup'?node.name:['Backreference','Subroutine'].includes(node.type)?node.ref:null;
  if(typeof name==='string'&&!/^[$_\p{IDS}][$\u200C\u200D\p{IDC}]*$/u.test(name)&&!aliases.has(name)){
   aliases.set(name,`$${aliases.size}_${name.replace(/^[^$_\p{IDS}]|[^$\u200C\u200D\p{IDC}]/ug,'_')}`);
  }
  for(const value of Object.values(node))if(Array.isArray(value))value.forEach(visit);else if(value&&typeof value==='object')visit(value);
 };
 visit(sourceAst);
 const sourceNames=new Map([...aliases].map(([name,alias])=>[alias,name]));
 targetGroups=targetGroups.filter(([n])=>!indices.has(n)).map(([n,name])=>[n-hidden.filter(h=>h<n).length,sourceNames.get(name)??name]);
 const translated=Object.create(null);
 for(const [n,name] of targetGroups)if(name)(translated[name]??=[]).push(n);
 if(!translationPreservesCaptures(original,translated,sourceGroups,targetGroups))throw Error('Regexp named capture numbering changed during ES translation');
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
export function createRegexpOperations(loadTranslator,loadParser,loadEmulatedRegexp){
 const compile=(details,flags=details.flags)=>{
  if(!details.options)return new RegExp(details.pattern,flags);
  if(!loadEmulatedRegexp||Object.keys(details.options).some(k=>!['hiddenCaptures','transfers'].includes(k)))throw Error('runtime RegExp emulation is unsupported');
  const EmulatedRegexp=loadEmulatedRegexp();
  return new EmulatedRegexp(details.pattern,flags,details.options);
 };
 const patterns=new Map();let translate,parser;
 const splitPatterns=new Map(),metadataBySource=new Map();
 // Interpolated patterns can come from unbounded input. Retain only a
 // bounded working set of short patterns, never subjects or match results.
 const remember=(cache,key,value)=>{
  if(key.length>4096)return;
  if(cache.size>=64&&!cache.has(key))cache.delete(cache.keys().next().value);
  cache.set(key,value);
 };
 const copyMetadata=([options,encoding,fixed,names,captures])=>{
  const groups=Object.create(null);
  for(const name of names)groups[name]=captures[name].slice();
  return [options,encoding,fixed,names.slice(),groups];
 };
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
 // A fatal decode already guarantees well-formed Unicode. Direct JS
 // callers may still supply strings with an unpaired surrogate.
 const unicode=(value,label)=>{
  if(typeof value!=='string')return decoder.decode(value);
  if(!value.isWellFormed())throw Error(label?`invalid Unicode Regexp split ${label}`:'invalid Unicode string');
  return value;
 };
 const splitText=(value,mode,label)=>{
  const text=unicode(value,label);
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
  const details=translate(asciiShorthand(source),{flags:effectiveFlags,accuracy:'strict',target:'ES2024',hasIndices:true,global:true,avoidSubclass:false,rules:{captureGroup:false}});
  const splitFlagSet=new Set(`${details.flags||''}dg`);
  if(!splitFlagSet.has('v'))splitFlagSet.add('u');
  const translatedFlags=[...splitFlagSet].join('');
  re=compile(details,translatedFlags);
  assertCaptureTranslation(parser,originalAst,re);
  remember(splitPatterns,key,re);return re;
 };
 const metadata=(...payload)=>{
   if(payload.length!==2)throw Error('invalid Regexp metadata request');
   let [source,options]=payload;source=unicode(source);options=Number(options);
   if(!Number.isInteger(options)||options<0||(options&~55)!==0||((options&16)!==0&&(options&32)!==0))throw Error('unsupported Regexp options');
   // Validate the original options before lookup. Inferring fixed
   // encoding below can change the key used by the matching engine.
   const requested=JSON.stringify([source,options]);
   const saved=metadataBySource.get(requested);
   if(saved)return copyMetadata(saved);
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
    const details=translate(normalized,{flags,accuracy:'strict',target:'ES2024',hasIndices:true,global:true,avoidSubclass:false,rules:{captureGroup:false}});
      re=compile(details);
   }
   {
    const original=namedCaptureMap(originalAst);
    assertCaptureTranslation(parse,originalAst,re);
    remember(patterns,key,re);
    const names=Object.keys(original),encoding=(options&32)?((options&16)?'BINARY':'US_ASCII'):(options&16)?'UTF_8':'US_ASCII';
    const result=[options,encoding,(options&16)!==0,names,original];
    remember(metadataBySource,requested,result);
    return copyMetadata(result);
   }
 };
 const split=(...payload)=>{
   const includeMatchData=true;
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
    // An ASCII-only /n pattern can split a UTF-8 subject in CRuby. Subject
    // character boundaries still apply; binary subjects remain unsupported.
    if(!asciiOnly(source))throw Error('unsupported non-ASCII Regexp noencoding source');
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
 };
 const match=(predicate,payload)=>{  if(payload.length!==4)throw Error('invalid Regexp request');
  let [source,options,input,start]=payload;
  source=unicode(source);
  input=unicode(input);
  options=Number(options);start=Number(start);
  if(!Number.isInteger(options)||options<0||(options&~55)!==0||((options&16)!==0&&(options&32)!==0))throw Error('unsupported Regexp options');
  if(!Number.isInteger(start))throw Error('invalid Regexp offset');
  const key=JSON.stringify([source,options]);let re=patterns.get(key);
  if(!re){
   translate??=loadTranslator();
   const flags=(options&1?'i':'')+(options&2?'x':'')+(options&4?'m':'');
   const details=translate(asciiShorthand(source),{flags,accuracy:'strict',target:'ES2024',hasIndices:true,global:true,avoidSubclass:false,rules:{captureGroup:false}});
    re=compile(details);
   if(!parser){const module=loadParser();parser=module.parse??module.default?.parse??module.default;}
   assertCaptureTranslation(parser,parser(asciiShorthand(source),{flags,rules:{captureGroup:false}}),re);
   remember(patterns,key,re);
  }
  if(predicate){
   const chars=[...input];if(start<0)start+=chars.length;
   if(start<0||start>chars.length)return false;
   re.lastIndex=chars.slice(0,start).join('').length;return re.test(input);
  }
  let byte=0,unit=0;const offsets=new Map([[0,0]]);
  for(const cp of input){byte+=encoder.encode(cp).length;unit+=cp.length;offsets.set(unit,byte);}
  if(start<0||start>byte)return null;
  const index=[...offsets].find(([,offset])=>offset===start)?.[0];
  if(index===undefined)throw Error('offset is inside a UTF-8 character');
  re.lastIndex=index;const found=re.exec(input);if(!found)return null;
  return found.indices.map(pair=>pair?pair.map(at=>{if(!offsets.has(at))throw Error('match splits a Unicode character');return offsets.get(at);}):null);
 };
 return {metadata,split,splitPattern,test:(...args)=>match(true,args),search:(...args)=>match(false,args)};
}
