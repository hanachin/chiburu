fn hash_clear_method(h:u32)->bool{h==H_HASH_CLEAR}
fn hash_clear_dispatch(v:Value,args:&[Value],objs:&mut HashObjects)->Result<Value,i64>{
    if !args.is_empty(){return Err(ERR_BASE+28);}let id=as_hash(v);let o=hash_get_obj(objs,id);hash_set_obj(objs,id,HashObj{start:o.start,len:0});Ok(v)
}
