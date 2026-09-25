fn hash_assoc_method(h:u32)->bool{
    #[cfg(op_hash_assoc)] if h==3519674212{return true;}
    #[cfg(op_hash_rassoc)] if h==3039195220{return true;}
    false
}
fn hash_assoc(v:Value,h:u32,arg:Value,objs:&HashObjects,elems:&HashValues,ao:&mut ArrayObjects,ac:&mut usize,av:&mut ArrayValues,au:&mut usize)->Result<Value,i64>{
    let o=hash_get_obj(objs,as_hash(v));let value_side=h==3039195220;
    let found=if value_side{hash_find_value(o,arg,elems)}else{hash_find_key(o,arg,elems)};
    if let Some(i)=found{let p=o.start as usize+2*i;return array_from_values(&[hash_elem_get(elems,p),hash_elem_get(elems,p+1)],ao,ac,av,au);}
    Ok(V_NIL)
}
