fn hash_replace_method(h:u32)->bool{h==2704835779}
fn hash_replace(v:Value,src:Value,objs:&mut HashObjects,elems:&mut HashValues,used:&mut usize)->Result<Value,i64>{
    if !is_hash(src){return Err(ERR_BASE+268);}if src==v{return Ok(v);}
    let id=as_hash(v);let o=hash_get_obj(objs,id);let so=hash_get_obj(objs,as_hash(src));let size=so.len as usize*2;
    let start=if so.len<=o.len{o.start as usize}else{if !elems.reserve(*used+size){return Err(ERR_BASE+258);}let start=*used;*used+=size;start};
    for i in 0..size{hash_elem_copy(elems,so.start as usize+i,start+i);}
    hash_set_obj(objs,id,HashObj{start:start as u32,len:so.len});
    #[cfg(op_hash_default_state)] hash_default_copy(v,src);
    Ok(v)
}
