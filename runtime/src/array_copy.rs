fn array_copy_method(h:u32)->bool{h==H_ARY_DUP}
fn array_copy_dispatch(v:Value,args:&[Value],objs:&mut ArrayObjects,count:&mut usize,elems:&mut ArrayValues,used:&mut usize)->Result<Value,i64>{
    if !args.is_empty(){return Err(ERR_BASE+28);}let n=arr_get(objs,as_array(v)).len as usize;let out=array_copy_range(v,0,n,objs,count,elems,used)?;
    #[cfg(op_collection_subclass)] collection_set_class(out,collection_class(v));Ok(out)
}
