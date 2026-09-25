fn hash_class_method(h:u32)->bool{h==H_NEW}
fn hash_class_dispatch(regs:&[Value;MAX_REGS*MAX_FRAMES],depth:usize,args:&[Value],objs:&mut HashObjects,count:&mut usize,elems:&mut HashValues,used:&mut usize)->Result<Value,i64>{
    if !args.is_empty(){return Err(ERR_BASE+28);}hash_new(regs,depth,0,0,objs,count,elems,used).ok_or(ERR_BASE+52)
}
