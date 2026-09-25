fn hash_merge_fallback_method(h:u32)->bool{matches!(canonical_hash_method(h),H_HASH_MERGE|H_HASH_MERGE_SELF)}
fn hash_merge_fallback_dispatch(v:Value,h:u32,args:&[Value],objs:&mut HashObjects,count:&mut usize,elems:&mut HashValues,used:&mut usize)->Result<Value,i64>{
    if args.len()!=1||!is_hash(args[0]){return Err(if args.len()!=1{ERR_BASE+28}else{ERR_BASE+268});}let h=canonical_hash_method(h);let mut out=v;
    if h==H_HASH_MERGE{if *count>=MAX_HASHES{return Err(ERR_BASE+52);}let i=*count;*count+=1;hash_set_obj(objs,i,HashObj{start:*used as u32,len:0});out=v_hash(i);if !hash_concat(out,v,objs,*count,elems,used){return Err(ERR_BASE+152);}}
    if !hash_concat(out,args[0],objs,*count,elems,used){return Err(ERR_BASE+152);}Ok(out)
}
