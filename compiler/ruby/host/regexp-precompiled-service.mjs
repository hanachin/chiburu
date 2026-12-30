// Runtime half of finite, source-proved patterns. No translator/parser import.
// The split/match algorithms preserve the certified regexp-algorithms behavior.
export function createPrecompiledRegexpService(definitions,{replaceRegexp,searchRegexpBytes}={}){
 const encoder=new TextEncoder(),decoder=new TextDecoder('utf-8',{fatal:true});
 const patterns=new Map();
 for(const [source,options,pattern,flags,metadata,projection] of definitions){
  const splitFlags=new Set(`${flags||''}dg`);if(!splitFlags.has('v'))splitFlags.add('u');
  patterns.set(JSON.stringify([source,options]),{metadata,projection,
   match:new RegExp(pattern,flags),split:new RegExp(pattern,[...splitFlags].join(''))});
 }
 const lookup=(source,options)=>{
  const row=patterns.get(JSON.stringify([source,options]));
  if(!row)throw Error('Regexp source outside static release contract');return row;
 };
 // WIT exposes byte spans only. A transferred subgroup supplies the span
 // of its visible Ruby capture. A nonparticipating subgroup leaves it alone.
 const visible=(indices,projection)=>{
  if(!projection)return indices;
  const [hidden,transfers]=projection;
  const mapped=indices.slice();
  for(const [to,from] of transfers)for(const index of from){
   if(indices[index]!==undefined)mapped[to]=indices[index];
  }
  return mapped.filter((_,index)=>!hidden.includes(index));
 };
 const spans=value=>value===null?null:value.map(pair=>pair===null?null:{start:BigInt(pair[0]),end:BigInt(pair[1])});
 const integer=(value,label)=>{
  let result;if(typeof value==='bigint')result=value;else if(Number.isSafeInteger(value))result=BigInt(value);else throw Error(`invalid Regexp split ${label}`);
  if(result<-(1n<<60n)||result>((1n<<60n)-1n))throw Error(`invalid Regexp split ${label}`);return result;
 };
 const mode=(value,label,allowBinary=false)=>{
  const m=Number(value);if(!Number.isInteger(m)||![0,4,8].includes(m))throw Error(`invalid Regexp split ${label} encoding`);
  if(m===4&&!allowBinary)throw Error(`binary Regexp split ${label} is unsupported`);return m;
 };
 // A fatal decode already guarantees well-formed Unicode. Direct JS
 // callers may still supply strings with an unpaired surrogate.
 const unicode=(value,label)=>{
  if(typeof value!=='string')return decoder.decode(value);
  if(!value.isWellFormed())throw Error(label?`invalid Unicode Regexp split ${label}`:'invalid Unicode string');
  return value;
 };
 const text=(value,m,label)=>{
  const s=unicode(value,label);
  if(m===8&&[...s].some(c=>c.codePointAt(0)>127))throw Error(`invalid US-ASCII Regexp split ${label}`);return s;
 };
 const validOptions=o=>Number.isInteger(o)&&o>=0&&(o&~55)===0&&!((o&16)!==0&&(o&32)!==0);
 const metadata=(source,options)=>{
  source=unicode(source);options=Number(options);
  if(!validOptions(options))throw Error('unsupported Regexp options');
  const [o,encoding,fixed,names,captures]=lookup(source,options).metadata;
  return {ok:{options:BigInt(o),encoding,fixed,names:[...names],captures:captures.map(([name,indices])=>({name,indices:indices.map(BigInt)}))}};
 };
 const match=(predicate,source,options,input,start)=>{
  source=unicode(source);input=unicode(input);options=Number(options);start=Number(start);
  if(!validOptions(options))throw Error('unsupported Regexp options');if(!Number.isInteger(start))throw Error('invalid Regexp offset');
  const row=lookup(source,options),re=row.match;
  if(predicate){const chars=[...input];if(start<0)start+=chars.length;if(start<0||start>chars.length)return false;re.lastIndex=chars.slice(0,start).join('').length;return re.test(input);}
  let byte=0,unit=0;const offsets=new Map([[0,0]]);
  for(const cp of input){byte+=encoder.encode(cp).length;unit+=cp.length;offsets.set(unit,byte);}
  if(start<0||start>byte)return null;
  const index=[...offsets].find(([,offset])=>offset===start)?.[0];if(index===undefined)throw Error('offset is inside a UTF-8 character');
  re.lastIndex=index;const found=re.exec(input);if(!found)return null;
  return visible(found.indices,row.projection).map(pair=>pair?pair.map(at=>{if(!offsets.has(at))throw Error('match splits a Unicode character');return offsets.get(at);}):null);
 };
 const split=(source,options,input,limit,sourceEncoding,inputEncoding)=>{
  sourceEncoding=mode(sourceEncoding,'source',true);inputEncoding=mode(inputEncoding,'subject');
  source=text(source,sourceEncoding,'source');input=text(input,inputEncoding,'subject');options=integer(options,'options');limit=integer(limit,'limit');
  if(options<0n||options>55n||(options&~55n)!==0n||((options&16n)!==0n&&(options&32n)!==0n))throw Error('unsupported Regexp options');
  const bits=Number(options);if(sourceEncoding===4&&(bits&32)===0)throw Error('binary Regexp source is unsupported');
  if(input.length===0)return {ok:{fields:[],'last-match':null}};
  if(limit===1n)return {ok:{fields:[encoder.encode(input)],'last-match':null}};
  if(bits&32&&[...source].some(c=>c.codePointAt(0)>=128))throw Error('unsupported non-ASCII Regexp noencoding source');
  const row=lookup(source,bits),re=row.split,output=[],limitEnabled=limit>0n;
  const add=value=>{if(output.length>=4096)throw Error('guest array count');output.push(value);};
  const boundaries=new Set([0]),offsets=new Map([[0,0]]);let unit=0,byte=0;
  for(const char of input){unit+=char.length;byte+=encoder.encode(char).length;boundaries.add(unit);offsets.set(unit,byte);}
  let fieldStart=0,searchIndex=0,fieldCount=0,lastMatch=null;
  while(searchIndex<=input.length){
   re.lastIndex=searchIndex;const found=re.exec(input);if(!found)break;
   const indices=visible(found.indices,row.projection);
   const span=indices[0];if(!span)throw Error('Regexp split translator omitted match indices');
   const [start,end]=span;if(!boundaries.has(start)||!boundaries.has(end))throw Error('Regexp split match is inside a Unicode character');
   if(start===fieldStart&&end===start){searchIndex=start>=input.length?input.length+1:(input.codePointAt(start)>0xffff?start+2:start+1);continue;}
   add(input.slice(fieldStart,start));fieldCount++;
   for(let i=1;i<indices.length;i++){const capture=indices[i];if(!capture)continue;
    if(!boundaries.has(capture[0])||!boundaries.has(capture[1]))throw Error('Regexp split capture is inside a Unicode character');add(input.slice(capture[0],capture[1]));}
   fieldStart=end;
   if(limitEnabled&&BigInt(fieldCount)>=limit-1n){lastMatch=indices.map(pair=>pair?pair.map(at=>{if(!offsets.has(at))throw Error('Regexp split match is inside a Unicode character');return offsets.get(at);}):null);break;}
   searchIndex=end===start?(start>=input.length?input.length+1:(input.codePointAt(start)>0xffff?start+2:start+1)):end;
  }
  add(input.slice(fieldStart));if(limit===0n)while(output.length&&output[output.length-1]==='')output.pop();
  return {ok:{fields:output.map(s=>encoder.encode(s)),'last-match':spans(lastMatch)}};
 };
 const arity=(args,n,label)=>{if(args.length!==n)throw Error(`invalid Regexp ${label}request`);};
 const patternFor=(s,o)=>{
  const row=lookup(s,o);return [row.split,i=>visible(i,row.projection),new Map(row.metadata[4])];
 };
 return {metadata:(...args)=>{arity(args,2,'metadata ');return metadata(...args);},
  split:(...args)=>{arity(args,6,'split ');return split(...args);},
  "search-bytes":(...args)=>searchRegexpBytes(patternFor,...args),
  replace:(...args)=>replaceRegexp(patternFor,...args),
  "replace-bytes":(...args)=>replaceRegexp(patternFor,...args,true),
  test:(...args)=>{arity(args,4,'');return {ok:match(true,...args)};},
  search:(...args)=>{arity(args,4,'');return {ok:spans(match(false,...args))};}};
}
