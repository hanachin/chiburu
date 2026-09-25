fn array_pop_shift_method(h:u32)->bool{(cfg!(op_array_pop)&&h==H_ARRAY_POP)||(cfg!(op_array_shift)&&h==H_ARRAY_SHIFT)}
fn array_pop_shift_dispatch(v:Value,h:u32,args:&[Value],objs:&mut ArrayObjects,count:&mut usize,elems:&mut ArrayValues,used:&mut usize)->Result<Value,i64>{
    if args.len()>1||(h==H_ARRAY_POP&&!args.is_empty()){return Err(ERR_BASE+28);}let o=arr_get(objs,as_array(v));let n=o.len as usize;let back=h==H_ARRAY_POP;
    if args.is_empty(){if n==0{return Ok(V_NIL);}let index=if back{n-1}else{0};return Ok(array_remove_at(v,index as i64,objs,elems));}
    if !is_int(args[0]){return Err(ERR_BASE+268);}let wanted=as_int(args[0]);if wanted<0{return Err(ERR_BASE+28);}let take=(wanted as u64).min(n as u64) as usize;
    let result=array_copy_range(v,0,take,objs,count,elems,used)?;array_remove_prefix(v,take,objs,elems);Ok(result)
}
