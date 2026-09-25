fn hash_key_query_method(h:u32)->bool{matches!(canonical_hash_method(h),759847593|3215305440)}
fn hash_key_query(v:Value,key:Value,objs:&HashObjects,elems:&HashValues)->Value{
    let o=hash_get_obj(objs,as_hash(v));
    v_bool(hash_find_key(o,key,elems).is_some())
}
