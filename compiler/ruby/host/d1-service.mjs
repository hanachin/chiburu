const decode=v=>{
  if(v.kind===0)return null;
  if(v.kind===1){const n=Number(v.text);if(!/^-?(0|[1-9][0-9]*)$/.test(v.text)||!Number.isSafeInteger(n))throw Error('D1 integer precision');return n;}
  if(v.kind===2){const n=Number(v.text);if(!Number.isFinite(n)||v.text.trim()==='')throw Error('D1 float');return n;}
  if(v.kind===3)return v.text;
  if(v.kind===4)return v.bytes;
  throw Error('D1 value kind');
};
const encode=v=>{
  const base={text:'',bytes:new Uint8Array()};
  if(v===null)return {...base,kind:0};
  if(typeof v==='number'){if(!Number.isFinite(v))throw Error('D1 nonfinite result');return {...base,kind:Number.isSafeInteger(v)?1:2,text:String(v)};}
  if(typeof v==='string')return {...base,kind:3,text:v};
  if(v instanceof ArrayBuffer)return {...base,kind:4,bytes:new Uint8Array(v)};
  if(v instanceof Uint8Array)return {...base,kind:4,bytes:new Uint8Array(v)};
  if(Array.isArray(v)&&v.every(b=>Number.isInteger(b)&&b>=0&&b<=255))return {...base,kind:4,bytes:new Uint8Array(v)};
  throw Error('D1 unsupported result cell');
};
export function createD1Service(databases){
  return {query:async(database,sql,params)=>{
    if(!Object.hasOwn(databases,database))throw Error('D1 binding missing');
    const stmt=databases[database].prepare(sql);
    const result=await (params.length?stmt.bind(...params.map(decode)):stmt).all();
    if(!result.success)throw Error(result.error??'D1 query failed');
    return {ok:{rows:(result.results??[]).map(row=>({columns:Object.entries(row).map(([name,value])=>({name,value:encode(value)}))})),
      changes:BigInt(result.meta?.changes??0),'last-row-id':BigInt(result.meta?.last_row_id??0)}};
  }};
}
