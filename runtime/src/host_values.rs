#[cfg(op_float)] static mut HOST_FLOATS:*const f64=core::ptr::null();
#[unsafe(no_mangle)] pub extern "C" fn host_is_float(v:Value)->u32{
 #[cfg(op_float)] unsafe{return (HOST_ACTIVE&&is_float(v)) as u32;}
 #[cfg(not(op_float))] {let _=v;0}
}
#[cfg(op_float)] #[unsafe(no_mangle)] pub extern "C" fn host_float_value(v:Value)->f64{unsafe{if HOST_ACTIVE&&is_float(v){*HOST_FLOATS.add(float_index(v))}else{f64::NAN}}}
// Read-only Value inspection. Valid only inside tiny_host.call; never retain these pointers.
static mut HOST_ACTIVE:bool=false;
static mut HOST_ARRAYS:*const ArrayObj=core::ptr::null();
static mut HOST_ARRAY_VALUES:*const Value=core::ptr::null();
static mut HOST_HASHES:*const HashObj=core::ptr::null();
static mut HOST_HASH_VALUES:*const Value=core::ptr::null();
static mut HOST_IREPS:*const Irep=core::ptr::null();
static mut HOST_IREP_COUNT:usize=0;
static mut HOST_PROGRAM_LEN:usize=0;
#[unsafe(no_mangle)] pub extern "C" fn host_string_len(v:Value)->u32{unsafe{if HOST_ACTIVE&&is_str(v){str_len(v) as u32}else{0}}}
#[unsafe(no_mangle)] pub extern "C" fn host_string_byte(v:Value,i:u32)->u32{unsafe{if HOST_ACTIVE&&is_str(v)&&(i as usize)<str_len(v){str_byte(v,i as usize) as u32}else{0}}}
#[unsafe(no_mangle)] pub extern "C" fn host_is_symbol(v:Value)->u32{unsafe{(HOST_ACTIVE&&symbol_hash_value(v).is_some()) as u32}}
#[unsafe(no_mangle)] pub extern "C" fn host_symbol_len(v:Value)->u32{unsafe{
 if !HOST_ACTIVE{return 0;}let Some(hash)=symbol_hash_value(v)else{return 0;};
 symbol_name_by_hash(core::slice::from_raw_parts(HOST_IREPS,MAX_IREPS),HOST_IREP_COUNT,hash,HOST_PROGRAM_LEN).map(|name|str_len(name) as u32).unwrap_or(0)
}}
#[unsafe(no_mangle)] pub extern "C" fn host_symbol_byte(v:Value,i:u32)->u32{unsafe{
 if !HOST_ACTIVE{return 0;}let Some(hash)=symbol_hash_value(v)else{return 0;};
 let Some(name)=symbol_name_by_hash(core::slice::from_raw_parts(HOST_IREPS,MAX_IREPS),HOST_IREP_COUNT,hash,HOST_PROGRAM_LEN)else{return 0;};
 if (i as usize)<str_len(name){str_byte(name,i as usize) as u32}else{0}
}}
#[unsafe(no_mangle)] pub extern "C" fn host_collection_len(v:Value)->u32{unsafe{
 if !HOST_ACTIVE{return 0;}
 if is_array(v)&&as_array(v)<MAX_ARRAYS{return (*HOST_ARRAYS.add(as_array(v))).len as u32;}
 if is_hash(v)&&as_hash(v)<MAX_HASHES{return (*HOST_HASHES.add(as_hash(v))).len as u32;}0
}}
#[unsafe(no_mangle)] pub extern "C" fn host_collection_get(v:Value,i:u32,key:u32)->Value{unsafe{
 if !HOST_ACTIVE{return V_NIL;}
 if is_array(v)&&as_array(v)<MAX_ARRAYS{let o=*HOST_ARRAYS.add(as_array(v));if i<o.len as u32{return *HOST_ARRAY_VALUES.add(o.start as usize+i as usize);}}
 if is_hash(v)&&as_hash(v)<MAX_HASHES{let o=*HOST_HASHES.add(as_hash(v));if i<o.len as u32{return *HOST_HASH_VALUES.add(o.start as usize+2*i as usize+if key==1{0}else{1});}}
 V_NIL
}}

fn host_inspect(v:Value,out:&mut[u8;4096],used:&mut usize,mut arrays:ArrayBits,mut hashes:HashBits,ao:&ArrayObjects,av:&ArrayValues,ho:&HashObjects,hv:&HashValues,irs:&[Irep;MAX_IREPS],ni:usize,len:usize)->Result<(),i64>{
 fn emit(out:&mut[u8;4096],used:&mut usize,s:&[u8])->Result<(),i64>{if *used+s.len()>out.len(){return Err(ERR_BASE+272);}out[*used..*used+s.len()].copy_from_slice(s);*used+=s.len();Ok(())}
 if v==V_NIL{return emit(out,used,b"nil");}if v==V_TRUE{return emit(out,used,b"true");}if v==V_FALSE{return emit(out,used,b"false");}
 if is_int(v){let n=as_int(v);let mut value=if n<0{-n}else{n} as u64;let mut digits=[0u8;20];let mut start=20;loop{start-=1;digits[start]=b'0'+(value%10) as u8;value/=10;if value==0{break;}}if n<0{emit(out,used,b"-")?;}return emit(out,used,&digits[start..]);}
 if is_str(v){emit(out,used,b"\"")?;for i in 0..str_len(v){let b=str_byte(v,i);match b{b'"'|b'\\'=>{emit(out,used,&[b'\\',b])?;},10=>emit(out,used,b"\\n")?,13=>emit(out,used,b"\\r")?,9=>emit(out,used,b"\\t")?,_=>emit(out,used,&[b])?,}}return emit(out,used,b"\"");}
 if is_array(v){let id=as_array(v);if arrays.has(id){return emit(out,used,b"[...]");}arrays.insert(id);let o=arr_get(ao,id);emit(out,used,b"[")?;for i in 0..o.len as usize{if i!=0{emit(out,used,b", ")?;}host_inspect(elem_get(av,o.start as usize+i),out,used,arrays,hashes,ao,av,ho,hv,irs,ni,len)?;}return emit(out,used,b"]");}
 if is_hash(v){let id=as_hash(v);if hashes.has(id){return emit(out,used,b"{...}");}hashes.insert(id);let o=hash_get_obj(ho,id);emit(out,used,b"{")?;for i in 0..o.len as usize{if i!=0{emit(out,used,b", ")?;}host_inspect(hash_elem_get(hv,o.start as usize+2*i),out,used,arrays,hashes,ao,av,ho,hv,irs,ni,len)?;emit(out,used,b"=>")?;host_inspect(hash_elem_get(hv,o.start as usize+2*i+1),out,used,arrays,hashes,ao,av,ho,hv,irs,ni,len)?;}return emit(out,used,b"}");}
 if let Some(h)=symbol_hash_value(v){let name=symbol_name_by_hash(irs,ni,h,len).ok_or(ERR_BASE+272)?;emit(out,used,b":")?;for i in 0..str_len(name){emit(out,used,&[str_byte(name,i)])?;}return Ok(());}
 emit(out,used,b"#<Object>")
}
