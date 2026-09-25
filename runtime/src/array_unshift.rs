fn array_unshift_method(h:u32)->bool{canonical_array_method(h)==H_ARRAY_UNSHIFT}
fn array_unshift_dispatch(v:Value,values:&[Value],objs:&mut ArrayObjects,elems:&mut ArrayValues,used:&mut usize)->Result<Value,i64>{
    if values.is_empty(){return Ok(v);}let old=arr_get(objs,as_array(v)).len as usize;
    for _ in values{if !array_push(v,V_NIL,objs,elems,used){return Err(ERR_BASE+141);}}
    let o=arr_get(objs,as_array(v));for i in (0..old).rev(){let x=elem_get(elems,o.start as usize+i);elem_set(elems,o.start as usize+i+values.len(),x);}
    for (i,x) in values.iter().enumerate(){elem_set(elems,o.start as usize+i,*x);}Ok(v)
}
