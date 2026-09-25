fn hash_copy_method(h:u32)->bool{h==H_HASH_DUP}
fn hash_copy_dispatch(v:Value,args:&[Value],objs:&mut HashObjects,count:&mut usize,elems:&mut HashValues,used:&mut usize)->Result<Value,i64>{
    if !args.is_empty(){return Err(ERR_BASE+28);}if *count>=MAX_HASHES{return Err(ERR_BASE+52);}let i=*count;*count+=1;hash_set_obj(objs,i,HashObj{start:*used as u32,len:0});let out=v_hash(i);
    if !hash_concat(out,v,objs,*count,elems,used){return Err(ERR_BASE+152);}Ok(out)
}
