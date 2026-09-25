#[cfg(op_native_class_copy)] static mut COLLECTION_STRING_CLASS:Pool<ClassKey,512>=Pool::new(0,MAX_STRINGS);
#[cfg(op_native_class_copy)] static mut COLLECTION_RANGE_CLASS:[ClassKey;MAX_RANGES]=[0 as ClassKey;MAX_RANGES];
#[cfg(op_collection_subclass)] static mut COLLECTION_ARRAY_CLASS:[ClassKey;MAX_ARRAYS]=[0 as ClassKey;MAX_ARRAYS];
#[cfg(op_collection_subclass)] static mut COLLECTION_HASH_CLASS:[ClassKey;MAX_HASHES]=[0 as ClassKey;MAX_HASHES];
fn collection_class(v:Value)->ClassKey{
    #[cfg(op_collection_subclass)] unsafe{
        if is_array(v){return core::ptr::addr_of!(COLLECTION_ARRAY_CLASS).cast::<ClassKey>().add(as_array(v)).read();}
        if is_hash(v){return core::ptr::addr_of!(COLLECTION_HASH_CLASS).cast::<ClassKey>().add(as_hash(v)).read();}
        #[cfg(op_native_class_copy)] {
            if is_str(v)&&v&STRING_HANDLE!=0{return (&*core::ptr::addr_of!(COLLECTION_STRING_CLASS)).as_ptr().add(((v>>3)&0x0fff_ffff) as usize).read();}
            if is_range(v){return core::ptr::addr_of!(COLLECTION_RANGE_CLASS).cast::<ClassKey>().add((native_id(v)-N_RANGE_BASE) as usize).read();}
        }
    }0
}
#[cfg(op_collection_subclass)] fn collection_set_class(v:Value,class:ClassKey){unsafe{
    if is_array(v){core::ptr::addr_of_mut!(COLLECTION_ARRAY_CLASS).cast::<ClassKey>().add(as_array(v)).write(class);}
    if is_hash(v){core::ptr::addr_of_mut!(COLLECTION_HASH_CLASS).cast::<ClassKey>().add(as_hash(v)).write(class);}
    #[cfg(op_native_class_copy)] {
        if is_str(v)&&v&STRING_HANDLE!=0{(&mut *core::ptr::addr_of_mut!(COLLECTION_STRING_CLASS)).as_mut_ptr().add(((v>>3)&0x0fff_ffff) as usize).write(class);}
        if is_range(v){core::ptr::addr_of_mut!(COLLECTION_RANGE_CLASS).cast::<ClassKey>().add((native_id(v)-N_RANGE_BASE) as usize).write(class);}
    }
}}

fn hash_stored_key(v:Value)->Value{
    #[cfg(op_string_mut)] if is_str(v)&&!string_frozen(v){return string_raw(v)|STRING_FROZEN_SPAN;}
    v
}
