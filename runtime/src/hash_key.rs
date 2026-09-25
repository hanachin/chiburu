fn hash_key_method(h:u32)->bool{h==H_HASH_KEY}
fn hash_key_dispatch(v:Value,args:&[Value],objs:&HashObjects,elems:&HashValues)->Result<Value,i64>{
    if args.len()!=1{return Err(ERR_BASE+28);}let o=hash_get_obj(objs,as_hash(v));
    Ok(hash_find_value(o,args[0],elems).map(|i|hash_elem_get(elems,o.start as usize+2*i)).unwrap_or(V_NIL))
}
