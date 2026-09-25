fn hash_shift_method(h:u32)->bool{h==1409389383}
fn hash_shift(v:Value,objs:&mut HashObjects,elems:&mut HashValues,ao:&mut ArrayObjects,ac:&mut usize,av:&mut ArrayValues,au:&mut usize)->Result<Value,i64>{
    let id=as_hash(v);let o=hash_get_obj(objs,id);let n=o.len as usize;
    if n==0{return Ok(V_NIL);}
    let p=o.start as usize;
    let pair=array_from_values(&[hash_elem_get(elems,p),hash_elem_get(elems,p+1)],ao,ac,av,au)?;
    hash_set_obj(objs,id,HashObj{start:o.start+2,len:o.len-1});
    Ok(pair)
}
