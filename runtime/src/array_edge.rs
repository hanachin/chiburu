fn array_edge_method(h:u32)->bool{(cfg!(op_array_first)&&h==H_ARRAY_FIRST)||(cfg!(op_array_last)&&h==H_ARRAY_LAST)}
fn array_edge_dispatch(v:Value,h:u32,args:&[Value],objs:&mut ArrayObjects,count:&mut usize,elems:&mut ArrayValues,used:&mut usize)->Result<Value,i64>{
    if args.len()>1{return Err(ERR_BASE+28);}let o=arr_get(objs,as_array(v));let n=o.len as usize;let back=h==H_ARRAY_LAST;
    if args.is_empty(){return Ok(array_index(v,if back{-1}else{0},objs,elems).unwrap_or(V_NIL));}
    if !is_int(args[0]){return Err(ERR_BASE+268);}let wanted=as_int(args[0]);if wanted<0{return Err(ERR_BASE+28);}let take=(wanted as u64).min(n as u64) as usize;let start=if back{n-take}else{0};
    array_copy_range(v,start,take,objs,count,elems,used)
}
