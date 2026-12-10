// Build-only sharing of private, read-only wire schemas. Property order is
// significant on the wire, so structural keys preserve JSON insertion order.
export function schemaConstants(values){
 const counts=new Map();
 const visit=value=>{const key=JSON.stringify(value);counts.set(key,(counts.get(key)??0)+1);if(value&&typeof value==='object')for(const child of Object.values(value))visit(child);};
 values.forEach(visit);
 const names=new Map(),declarations=[];
 const raw=value=>Array.isArray(value)?`[${value.map(emit).join(',')}]`:value&&typeof value==='object'?`{${Object.entries(value).map(([k,v])=>`${k==='__proto__'?'["__proto__"]':JSON.stringify(k)}:${emit(v)}`).join(',')}}`:JSON.stringify(value);
 function emit(value){
  const key=JSON.stringify(value);
  if(counts.get(key)<2||key.length<10)return raw(value);
  if(names.has(key))return names.get(key);
  const expression=raw(value),name='wireSchema'+declarations.length;
  names.set(key,name);declarations.push(`const ${name}=${expression};`);return name;
 }
 const expressions=values.map(emit);
 return {declarations:declarations.join('\n'),expressions};
}
