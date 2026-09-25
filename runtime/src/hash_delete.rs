fn hash_delete_method(h:u32)->bool{h==944554567}
fn hash_delete(v:Value,key:Value,objs:&mut HashObjects,elems:&mut HashValues)->Value{
    let id=as_hash(v);let o=hash_get_obj(objs,id);let n=o.len as usize;
    let Some(i)=hash_find_key(o,key,elems) else{return V_NIL};
    let p=o.start as usize+2*i;let value=hash_elem_get(elems,p+1);
    for j in i+1..n{let at=o.start as usize+2*j;hash_elem_copy(elems,at,at-2);hash_elem_copy(elems,at+1,at-1);}
    hash_set_obj(objs,id,HashObj{start:o.start,len:o.len-1});
    value
}
