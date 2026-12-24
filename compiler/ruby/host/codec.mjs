const encoder=new TextEncoder(), decoder=new TextDecoder('utf-8',{fatal:true,ignoreBOM:true});
const LIMIT=1048576, ITEMS=4096;
export function encode(type,value,storage,rackFields,rackNames,recordList){
  // The wire size is bounded even when the payload lives in text storage.
  // Reserve in one frame, so a length or a handle costs just one word.
  let frame=new Uint8Array(128), view=new DataView(frame.buffer);
  let size=0, referencedBytes=0;
  function reserve(n){
    const at=size;
    size+=n;
    if(size+referencedBytes>LIMIT)throw Error('WIT frame limit');
    if(size>frame.length){
      const next=new Uint8Array(Math.min(LIMIT,Math.max(size,frame.length*2)));
      next.set(frame);
      frame=next;
      view=new DataView(frame.buffer);
    }
    return at;
  }
  function number(n,method,value){
    const at=reserve(n);
    view[method](at,value,true);
  }
  function writeBytes(bytes){
    const at=reserve(4+bytes.length);
    view.setUint32(at,bytes.length,true);
    frame.set(bytes,at+4);
  }
  const reference=(table,id)=>{
    referencedBytes+=table.lookup(id).bytes;
    if(table.place)id=table.place(size,id);
    number(4,'setUint32',0x80000000+id);
  };
  const emit=(t,v,depth=0)=>{
    if(depth>32)throw Error('WIT nesting');
    const child=(t,v)=>emit(t,v,depth+1);
    switch(t.kind){
      case 'bool':if(v!==true&&v!==false)throw Error('WIT bool');number(1,'setUint8',v?1:0);break;
      case 'u8':case 'u32':case 's32':{
        const [lo,hi]=t.kind==='s32'?[-2147483648,2147483647]:[0,t.kind==='u8'?(t.max??255):4294967295];
        if(!Number.isInteger(v)||v<lo||v>hi)throw Error('WIT integer range');
        number(t.kind==='u8'?1:4,t.kind==='u8'?'setUint8':t.kind==='u32'?'setUint32':'setInt32',v);break;
      }
      case 's64':{
        if(typeof v!=='bigint'&&!Number.isSafeInteger(v))throw Error('WIT s64');
        v=BigInt(v);if(v<-(1n<<60n)||v>=(1n<<60n))throw Error('Ruby int61 range');number(8,'setBigInt64',v);break;
      }
      case 'f64':if(typeof v!=='number')throw Error('WIT f64');number(8,'setFloat64',v);break;
      case 'string':
        // Keep small Host values in the GC frame (up to 16 UTF-16
        // units). Column names go straight to byte-based Hash operations.
        // Measured serializer results are already ready for delivery.
        if(storage && (!storage.place || typeof v!=='string' || v.length>16)){
          reference(storage,storage.keep(v));
          break;
        }
        if (rackNames?.has(v)) {
          v=rackNames.get(v);
        } else {
          if(typeof v!=='string'||!v.isWellFormed())throw Error('WIT string');
          v=encoder.encode(v);
        }
        writeBytes(v);break;
      case 'option':number(1,'setUint8',v===null?0:1);if(v!==null)child(t.args[0],v);break;
      case 'tuple':
        if(!Array.isArray(v)||v.length!==t.args.length)throw Error('WIT tuple');
        t.args.forEach((item,index)=>child(item,v[index]));break;
      case 'list':
        if(t.args[0].kind==='u8'){
          if(rackFields && typeof v==='string'){
            const id=rackFields.keep(v,true);
            if(id){reference(rackFields,id);break;}
            v=encoder.encode(v);
          }
          if(!(v instanceof Uint8Array))throw Error('WIT bytes');
          // Ruby UTF-8 strings may contain arbitrary bytes. Only a strict
          // decode preserving the BOM proves the original width and validity.
          if(t.ruby_encoding==='utf8' && storage?.place && v.length>16 && v.length<=LIMIT){
            let text;
            try { text=decoder.decode(v); }
            catch(error){ if(!(error instanceof TypeError))throw error; }
            if(text!==undefined){
              reference(storage,storage.keep(storage.measured(text,v.length)));
              break;
            }
          }
          writeBytes(v);
        }else{
          if(!Array.isArray(v)||v.length>ITEMS)throw Error('WIT list');
          number(4,'setUint32',v.length);
          if(recordList && t.row_map && v.length>1){
            // A private writer may omit fields but must charge their complete
            // wire widths, including UTF-8 bytes held by reference.
            recordList(t.args[0],v,child,n=>{
              referencedBytes+=n;
              if(size+referencedBytes>LIMIT)throw Error('WIT frame limit');
              return size+referencedBytes;
            },encode);
          }else for(const x of v)child(t.args[0],x);
        }break;
      case 'record':{
        if(!v||typeof v!=='object'||Array.isArray(v))throw Error('WIT record');
        const names=Object.keys(t.fields);
        if(names.length!==Object.keys(v).length)throw Error('WIT record');
        for(const name of names){
          if(!Object.hasOwn(v,name))throw Error('WIT record field');
          child(t.fields[name],v[name]);
        }
        break;
      }
      default:throw Error('unsupported WIT type '+t.kind);
    }
  };
  emit(type,value);
  return frame.subarray(0,size);
}
export function decode(type,bytes,storage,borrowBytes){
  if(!(bytes instanceof Uint8Array)||bytes.length>LIMIT)throw Error('WIT frame');
  let pos=0;
  const view=new DataView(bytes.buffer,bytes.byteOffset,bytes.byteLength);
  const advance=n=>{if(!Number.isSafeInteger(n)||n<0||pos+n>bytes.length)throw Error('WIT buffer bounds');const start=pos;pos+=n;return start;};
  const span=n=>new Uint8Array(bytes.buffer,bytes.byteOffset+advance(n),n);
  const number=(n,method)=>view[method](advance(n),true);
  const read=(t,depth=0)=>{
    if(depth>32)throw Error('WIT nesting');
    switch(t.kind){
      case 'u8':return number(1,'getUint8');case 'u32':return number(4,'getUint32');case 's32':return number(4,'getInt32');case 'f64':return number(8,'getFloat64');
      case 's64':{const n=number(8,'getBigInt64');if(n<-(1n<<60n)||n>=(1n<<60n))throw Error('Ruby int61 range');return n;}
      case 'bool':{const n=number(1,'getUint8');if(n>1)throw Error('WIT bool');return n===1;}
      case 'string':{
        const width=number(4,'getUint32');
        if(storage && width>=0x80000000){
          const entry=storage.lookup(width-0x80000000,pos-4);
          if(!storage.packed)advance(entry.bytes);
          return entry.text;
        }
        return decoder.decode(span(width));
      }
      case 'option':{const n=number(1,'getUint8');if(n>1)throw Error('WIT option');return n===0?null:read(t.args[0],depth+1);}
      case 'tuple':return t.args.map(item=>read(item,depth+1));
      case 'list':{
        const n=number(4,'getUint32');
        if(t.args[0].kind==='u8'){
          if(storage?.packed && n>=0x80000000)return storage.body(n-0x80000000,pos-4);
          const data=span(n);
          return borrowBytes ? data : data.slice();
        }
        if(n>ITEMS)throw Error('WIT list limit');
        return Array.from({length:n},()=>read(t.args[0],depth+1));
      }
      case 'record':return Object.fromEntries(Object.entries(t.fields).map(([k,v])=>[k,read(v,depth+1)]));
      default:throw Error('unsupported WIT type '+t.kind);
    }
  };
  const result=read(type);if(pos!==bytes.length)throw Error('WIT trailing bytes');return result;
}
