// Optional embedding interface. Registration persists until host_reset().
// Module keys are 1-based; zero denotes Object. Callback arguments use VM Value tags.
#[derive(Copy,Clone)]
struct HostMethod { owner:ClassKey, hash:u32, callback:u32 }
const EMPTY_HOST_METHOD:HostMethod=HostMethod{owner:0,hash:0,callback:0};
static mut HOST_CLASSES:[UserClass;MAX_CLASSES]=[EMPTY_USER_CLASS;MAX_CLASSES];
static mut HOST_CLASS_COUNT:usize=0;
static mut HOST_METHODS:[HostMethod;MAX_METHODS]=[EMPTY_HOST_METHOD;MAX_METHODS];
static mut HOST_METHOD_COUNT:usize=0;
static mut HOST_REPLY:[u8;ARENA_SIZE]=[0;ARENA_SIZE];
static mut HOST_REPLY_PTR:*mut u8=core::ptr::null_mut();
static mut HOST_REPLY_CAPACITY:usize=ARENA_SIZE;
static mut HOST_REPLY_LEN:usize=0;
const HOST_REPLY_STRING:Value=u64::MAX;
const HOST_REPLY_ERROR:Value=u64::MAX-1;
const HOST_REPLY_VALUE:Value=u64::MAX-2;
const HOST_VALUE_NULL:u8=0;
const HOST_VALUE_FALSE:u8=1;
const HOST_VALUE_TRUE:u8=2;
const HOST_VALUE_INTEGER:u8=3;
const HOST_VALUE_FLOAT:u8=4;
const HOST_VALUE_STRING:u8=5;
const HOST_VALUE_ARRAY:u8=6;
const HOST_VALUE_OBJECT:u8=7;

fn host_reply_take(pos:&mut usize,n:usize)->Result<*const u8,i64>{unsafe{
 if *pos>HOST_REPLY_LEN||n>HOST_REPLY_LEN-*pos{return Err(ERR_BASE+272);}
 let out=host_reply_ptr().add(*pos);*pos+=n;Ok(out)
}}
fn host_reply_u8(pos:&mut usize)->Result<u8,i64>{unsafe{Ok(*host_reply_take(pos,1)?)}}
fn host_reply_u32(pos:&mut usize)->Result<u32,i64>{unsafe{
 let p=host_reply_take(pos,4)?;Ok((*p as u32)|((*p.add(1) as u32)<<8)|((*p.add(2) as u32)<<16)|((*p.add(3) as u32)<<24))
}}
fn host_reply_u64(pos:&mut usize)->Result<u64,i64>{unsafe{
 let p=host_reply_take(pos,8)?;let mut out=0u64;let mut i=0usize;while i<8{out|=(*p.add(i) as u64)<<(8*i);i+=1;}Ok(out)
}}
fn host_decode_value(
 pos:&mut usize,depth:usize,arena_used:&mut usize,
 array_objs:&mut ArrayObjects,array_obj_count:&mut usize,array_elems:&mut ArrayValues,array_elem_used:&mut usize,
 hash_objs:&mut HashObjects,hash_obj_count:&mut usize,hash_elems:&mut HashValues,hash_elem_used:&mut usize,
 #[cfg(op_float)] floats:&mut [f64;MAX_FLOATS],#[cfg(op_float)] float_count:&mut usize,
)->Result<Value,i64>{
 if depth>32{return Err(ERR_BASE+272);}
 match host_reply_u8(pos)?{
  HOST_VALUE_NULL=>Ok(V_NIL),HOST_VALUE_FALSE=>Ok(V_FALSE),HOST_VALUE_TRUE=>Ok(V_TRUE),
  HOST_VALUE_INTEGER=>{let n=host_reply_u64(pos)? as i64;if n<INT_MIN_VALUE||n>INT_MAX_VALUE{return Err(ERR_BASE+267);}Ok(v_int(n))},
  HOST_VALUE_FLOAT=>{let bits=host_reply_u64(pos)?;
   #[cfg(op_float)] {if *float_count>=MAX_FLOATS{return Err(ERR_BASE+254);}let i=*float_count;*float_count+=1;floats[i]=f64::from_bits(bits);Ok(v_float(i))}
   #[cfg(not(op_float))] {let _=bits;Err(ERR_BASE+268)}
  },
  HOST_VALUE_STRING=>{let n=host_reply_u32(pos)? as usize;let p=host_reply_take(pos,n)?;arena_put_bytes(p,n,arena_used).ok_or(ERR_BASE+272)},
  HOST_VALUE_ARRAY=>{
   let n=host_reply_u32(pos)? as usize;if *array_obj_count>=MAX_ARRAYS{return Err(ERR_BASE+141);}let cap=if n<4{4}else{n};
   if cap>ARRAY_ELEMS||!array_elems.reserve(*array_elem_used+cap){return Err(ERR_BASE+141);}let start=*array_elem_used;*array_elem_used+=cap;
   let id=*array_obj_count;*array_obj_count+=1;arr_set(array_objs,id,ArrayObj{start:start as u32,len:n as u32,cap:cap as u32});
   let mut i=0usize;while i<n{let v=host_decode_value(pos,depth+1,arena_used,array_objs,array_obj_count,array_elems,array_elem_used,hash_objs,hash_obj_count,hash_elems,hash_elem_used,#[cfg(op_float)] floats,#[cfg(op_float)] float_count)?;elem_set(array_elems,start+i,v);i+=1;}
   while i<cap{elem_set(array_elems,start+i,V_NIL);i+=1;}Ok(v_array(id))
  },
  HOST_VALUE_OBJECT=>{
   let n=host_reply_u32(pos)? as usize;if *hash_obj_count>=MAX_HASHES||n>HASH_ELEMS/2{return Err(ERR_BASE+141);}let need=n.checked_mul(2).ok_or(ERR_BASE+141)?;
   if !hash_elems.reserve(*hash_elem_used+need){return Err(ERR_BASE+141);}let start=*hash_elem_used;*hash_elem_used+=need;
   let id=*hash_obj_count;*hash_obj_count+=1;hash_set_obj(hash_objs,id,HashObj{start:start as u32,len:n as u32});
   let mut i=0usize;while i<n{let kn=host_reply_u32(pos)? as usize;let kp=host_reply_take(pos,kn)?;let key=arena_put_bytes(kp,kn,arena_used).ok_or(ERR_BASE+272)?;
    let value=host_decode_value(pos,depth+1,arena_used,array_objs,array_obj_count,array_elems,array_elem_used,hash_objs,hash_obj_count,hash_elems,hash_elem_used,#[cfg(op_float)] floats,#[cfg(op_float)] float_count)?;
    hash_elem_set(hash_elems,start+i*2,hash_stored_key(key));hash_elem_set(hash_elems,start+i*2+1,value);i+=1;}Ok(v_hash(id))
  },
  _=>Err(ERR_BASE+272),
 }
}
fn host_decode_reply(
 arena_used:&mut usize,
 array_objs:&mut ArrayObjects,array_obj_count:&mut usize,array_elems:&mut ArrayValues,array_elem_used:&mut usize,
 hash_objs:&mut HashObjects,hash_obj_count:&mut usize,hash_elems:&mut HashValues,hash_elem_used:&mut usize,
 #[cfg(op_float)] floats:&mut [f64;MAX_FLOATS],#[cfg(op_float)] float_count:&mut usize,
)->Result<Value,i64>{let mut pos=0usize;let value=host_decode_value(&mut pos,0,arena_used,array_objs,array_obj_count,array_elems,array_elem_used,hash_objs,hash_obj_count,hash_elems,hash_elem_used,#[cfg(op_float)] floats,#[cfg(op_float)] float_count)?;unsafe{if pos!=HOST_REPLY_LEN{return Err(ERR_BASE+272);}}
Ok(value)}
#[cfg(not(chiburu_cli))]
#[cfg_attr(target_arch="wasm32", link(wasm_import_module="tiny_host"))]
unsafe extern "C"{fn call(id:u32,argc:u32,args:*const Value,kwc:u32,keys:*const u32,values:*const Value)->Value;}
#[unsafe(no_mangle)] pub extern "C" fn host_reset(){unsafe{HOST_CLASS_COUNT=0;HOST_METHOD_COUNT=0;HOST_REPLY_LEN=0;}}
#[unsafe(no_mangle)] pub extern "C" fn host_define_module(hash:u32,parent:u32)->u32{unsafe{
 if parent as usize>HOST_CLASS_COUNT{return 0;}
 let classes=&mut *core::ptr::addr_of_mut!(HOST_CLASSES);let count=&mut *core::ptr::addr_of_mut!(HOST_CLASS_COUNT);
 class_get_or_add(classes,count,hash,0,true,parent as ClassKey).map(|i|i as u32+1).unwrap_or(0)
}}
#[unsafe(no_mangle)] pub extern "C" fn host_define_method(owner:u32,hash:u32,callback:u32)->u32{unsafe{
 if owner as usize>HOST_CLASS_COUNT{return 0;}let methods=&mut *core::ptr::addr_of_mut!(HOST_METHODS);
 let i=(0..HOST_METHOD_COUNT).find(|&i|methods[i].owner==owner as ClassKey&&methods[i].hash==hash).unwrap_or(HOST_METHOD_COUNT);
 if i==MAX_METHODS{return 0;}if i==HOST_METHOD_COUNT{HOST_METHOD_COUNT+=1;}methods[i]=HostMethod{owner:owner as ClassKey,hash,callback};1
}}
#[unsafe(no_mangle)] pub extern "C" fn host_define_singleton_method(owner:u32,hash:u32,callback:u32)->u32{unsafe{
 if owner==0||owner as usize>HOST_CLASS_COUNT{return 0;}let key=singleton_key_from_index(owner as usize-1);let methods=&mut *core::ptr::addr_of_mut!(HOST_METHODS);
 let i=(0..HOST_METHOD_COUNT).find(|&i|methods[i].owner==key&&methods[i].hash==hash).unwrap_or(HOST_METHOD_COUNT);
 if i==MAX_METHODS{return 0;}if i==HOST_METHOD_COUNT{HOST_METHOD_COUNT+=1;}methods[i]=HostMethod{owner:key,hash,callback};1
}}
#[unsafe(no_mangle)] pub extern "C" fn host_has_method(owner:u32,hash:u32)->u32{unsafe{
 let methods=&*core::ptr::addr_of!(HOST_METHODS);(0..HOST_METHOD_COUNT).any(|i|methods[i].owner as u32==owner&&methods[i].hash==hash) as u32
}}
#[unsafe(no_mangle)] pub extern "C" fn host_reply_ptr()->*mut u8{unsafe{if HOST_REPLY_PTR.is_null(){core::ptr::addr_of_mut!(HOST_REPLY).cast::<u8>()}else{HOST_REPLY_PTR}}}
#[unsafe(no_mangle)] pub extern "C" fn host_reply_capacity()->u32{unsafe{HOST_REPLY_CAPACITY as u32}}
#[unsafe(no_mangle)] pub extern "C" fn host_reply_set_len(len:u32)->u32{unsafe{
 let Some((ptr,capacity))=memory_reserve(host_reply_ptr(),HOST_REPLY_CAPACITY,len as usize)else{return 0;};
 HOST_REPLY_PTR=ptr;HOST_REPLY_CAPACITY=capacity;HOST_REPLY_LEN=len as usize;1
}}
// HOST_REPLY_STRING copies bytes to a Ruby String. HOST_REPLY_VALUE decodes the typed value frame.

#[cfg(op_real_host)] include!("host_values.rs");
