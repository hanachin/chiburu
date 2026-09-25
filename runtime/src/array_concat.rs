fn array_concat_method(h:u32)->bool{h==H_PLUS}
fn array_concat_dispatch(v:Value,args:&[Value],objs:&mut ArrayObjects,count:&mut usize,elems:&mut ArrayValues,used:&mut usize)->Result<Value,i64>{
    if args.len()!=1{return Err(ERR_BASE+28);}array_plus(v,args[0],objs,count,elems,used)
}
