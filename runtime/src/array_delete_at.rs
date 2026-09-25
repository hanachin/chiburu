fn array_delete_at_method(h:u32)->bool{h==H_ARRAY_DELETE_AT}
fn array_delete_at_dispatch(v:Value,args:&[Value],objs:&mut ArrayObjects,elems:&mut ArrayValues)->Result<Value,i64>{
    if args.len()!=1{return Err(ERR_BASE+28);}if !is_int(args[0]){return Err(ERR_BASE+268);}
    Ok(array_remove_at(v,as_int(args[0]),objs,elems))
}
