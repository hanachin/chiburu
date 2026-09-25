fn array_query_method(h:u32)->bool{h==H_ARY_INCLUDE}
fn array_query_dispatch(v:Value,args:&[Value],objs:&ArrayObjects,elems:&ArrayValues,#[cfg(op_float)]floats:&[f64;MAX_FLOATS])->Result<Value,i64>{
    if args.len()!=1{return Err(ERR_BASE+28);}let o=arr_get(objs,as_array(v));
    for i in 0..o.len as usize{if array_value_equal(elem_get(elems,o.start as usize+i),args[0],objs,elems,#[cfg(op_float)]floats){return Ok(V_TRUE);}}Ok(V_FALSE)
}
