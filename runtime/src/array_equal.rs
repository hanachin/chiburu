fn array_equal_method(h:u32)->bool{h==H_ARY_EQ}
fn array_equal_dispatch(v:Value,args:&[Value],objs:&ArrayObjects,elems:&ArrayValues,#[cfg(op_float)]floats:&[f64;MAX_FLOATS])->Result<Value,i64>{
    if args.len()!=1{return Err(ERR_BASE+28);}Ok(v_bool(array_value_equal(v,args[0],objs,elems,#[cfg(op_float)]floats)))
}
