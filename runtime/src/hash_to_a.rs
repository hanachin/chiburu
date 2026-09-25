fn hash_to_a_method(h:u32)->bool{h==619415872}
fn hash_to_a(v:Value,objs:&HashObjects,elems:&HashValues,ao:&mut ArrayObjects,ac:&mut usize,av:&mut ArrayValues,au:&mut usize)->Result<Value,i64>{
    let o=hash_get_obj(objs,as_hash(v));let n=o.len as usize;
    let mut values=ArrayValues::new(V_NIL,ARRAY_ELEMS);
    if !values.reserve(n){return Err(ERR_BASE+141);}
    for i in 0..n{
        let p=o.start as usize+2*i;
        values[i]=array_from_values(&[hash_elem_get(elems,p),hash_elem_get(elems,p+1)],ao,ac,av,au)?;
    }
    array_from_values(&values[..n],ao,ac,av,au)
}
