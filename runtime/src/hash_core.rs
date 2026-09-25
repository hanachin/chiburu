#[cfg(any(op_hash_code,op_hash_code_set,op_hash_append,op_hash_replace_entries))]
static mut HASH_KEY_CODES:HashValues=HashValues::new(V_NIL,HASH_ELEMS);

fn hash_core_method(h:u32)->bool{
    let h=canonical_hash_method(h);
    hash_ext_core(h).is_some() ||
    (cfg!(chiburu_core_50)&&h==1267586367) || // __vm_hash_find
    (cfg!(chiburu_core_51)&&matches!(h,1459296072|2728147261)) || // []=/store, __vm_hash_store
    (cfg!(chiburu_core_53)&&h==2431966415) || // ==
    (cfg!(chiburu_core_54)&&h==416126566) || // eql?
    (cfg!(chiburu_core_55)&&h==3111536167) || // merge
    (cfg!(chiburu_core_56)&&h==3976445536) || // rehash
    (cfg!(chiburu_core_45)&&h==297952813) || // select
    (cfg!(chiburu_core_46)&&h==2234829510) || // reject
    (cfg!(chiburu_core_47)&&h==17212644) || // select!
    (cfg!(chiburu_core_48)&&h==2568710565) || // reject!
    (cfg!(chiburu_core_49)&&h==1883744943) || // value?
    (cfg!(chiburu_core_35)&&h==1947613349) || // []
    (cfg!(chiburu_core_36)&&h==2470140894) || // default
    (cfg!(chiburu_core_37)&&h==1740784714) || // delete
    (cfg!(chiburu_core_38)&&h==2910765027) || // fetch
    (cfg!(chiburu_core_39)&&h==2039784828) || // each_key
    (cfg!(chiburu_core_40)&&h==2953206010) // each_value
}
