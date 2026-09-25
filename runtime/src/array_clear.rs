fn array_clear_method(h:u32)->bool{h==H_ARRAY_CLEAR}
fn array_clear_dispatch(v:Value,args:&[Value],objs:&mut ArrayObjects,elems:&mut ArrayValues)->Result<Value,i64>{
    if !args.is_empty(){return Err(ERR_BASE+28);}let id=as_array(v);let mut o=arr_get(objs,id);
    for i in 0..o.len as usize{elem_set(elems,o.start as usize+i,V_NIL);}o.len=0;arr_set(objs,id,o);Ok(v)
}
