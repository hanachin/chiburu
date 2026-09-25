fn hash_values_method(h:u32)->bool{h==H_HASH_VALUES}
fn hash_values_dispatch(v:Value,args:&[Value],objs:&HashObjects,elems:&HashValues,ao:&mut ArrayObjects,ac:&mut usize,av:&mut ArrayValues,au:&mut usize)->Result<Value,i64>{
    if !args.is_empty(){return Err(ERR_BASE+28);}let o=hash_get_obj(objs,as_hash(v));let mut values=ArrayValues::new(V_NIL,ARRAY_ELEMS);let n=o.len as usize;if !values.reserve(n){return Err(ERR_BASE+141);}for i in 0..n{values[i]=hash_elem_get(elems,o.start as usize+2*i+1);}array_from_values(&values[..n],ao,ac,av,au)
}
