#[cfg(op_string_mut)] const STRING_HANDLE:Value=1<<60;
// Frozen Hash key copies need no mutable identity slot; bytes are immutable.
#[cfg(op_string_mut)] const STRING_FROZEN_SPAN:Value=1<<61;
#[cfg(op_string_mut)] const MAX_STRINGS:usize=capacity_setting(option_env!("CHIBURU_MAX_STRINGS"),4194304,268435455);
#[cfg(op_string_mut)] static mut STRING_OBJECTS:Pool<Value,512>=Pool::new(0,MAX_STRINGS);
#[cfg(op_string_mut)] static mut STRING_FROZEN:Pool<bool,512>=Pool::new(false,MAX_STRINGS);
#[cfg(op_string_mut)] static mut STRING_COUNT:usize=0;
#[cfg(op_string_mut)] static mut STRING_FAILED:bool=false;
fn string_frozen(v:Value)->bool{
    #[cfg(op_string_mut)] if is_str(v)&&v&STRING_FROZEN_SPAN!=0{return true;}
    #[cfg(op_string_mut)] unsafe{if is_str(v)&&v&STRING_HANDLE!=0{return (&*core::ptr::addr_of!(STRING_FROZEN)).as_ptr().add(((v>>3)&0x0fff_ffff) as usize).read();}}
    false
}
#[inline(always)] fn string_raw(v:Value)->Value {
    #[cfg(op_string_mut)] unsafe {if is_str(v)&&v&STRING_HANDLE!=0{return (&*core::ptr::addr_of!(STRING_OBJECTS)).as_ptr().add(((v>>3)&0x0fff_ffff) as usize).read();}}
    v
}
#[cfg(op_string_mut)] fn string_handle(raw:Value)->Value {unsafe{
    if STRING_COUNT>=MAX_STRINGS{STRING_FAILED=true;return TAG_STR;}
    let i=STRING_COUNT;
    if !(&mut *core::ptr::addr_of_mut!(STRING_OBJECTS)).reserve(i+1)||!(&mut *core::ptr::addr_of_mut!(STRING_FROZEN)).reserve(i+1){STRING_FAILED=true;return TAG_STR;}
    #[cfg(op_native_class_copy)] if !(&mut *core::ptr::addr_of_mut!(COLLECTION_STRING_CLASS)).reserve(i+1){STRING_FAILED=true;return TAG_STR;}
    STRING_COUNT+=1;(&mut *core::ptr::addr_of_mut!(STRING_OBJECTS)).as_mut_ptr().add(i).write(raw);
    STRING_HANDLE|((i as Value)<<3)|TAG_STR
}}
fn string_replace(recv:Value,value:Value)->Result<Value,i64> {
    if string_frozen(recv){return Err(ERR_BASE+288);}
    #[cfg(op_string_mut)] unsafe {if STRING_FAILED{return Err(ERR_BASE+279);}if recv&STRING_HANDLE!=0{
        (&mut *core::ptr::addr_of_mut!(STRING_OBJECTS)).as_mut_ptr().add(((recv>>3)&0x0fff_ffff) as usize).write((string_raw(value)&!STRING_BINARY)|(string_raw(recv)&STRING_BINARY));return Ok(recv);
    }}
    Err(ERR_BASE+268)
}
