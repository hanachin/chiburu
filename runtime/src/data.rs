const H_DATA_DEFINE:u32=1788839250;
fn data_class(v:Value,objects:&[UserObject;MAX_OBJECTS],classes:&[UserClass;MAX_CLASSES])->Option<usize>{
    if !is_user_object(v){return None;}
    let c=objects[user_object_index(v)].class as usize;
    if c<MAX_CLASSES&&classes[c].data_members!=V_NIL{Some(c)}else{None}
}
// Data validates required keyword names; Hash's default value is not a field.
fn data_hash_member(v:Value,key:Value,objs:&HashObjects,elems:&HashValues,count:usize)->Option<Value>{
    if !is_hash(v)||as_hash(v)>=count{return None;}
    let o=hash_get_obj(objs,as_hash(v));
    for i in 0..o.len as usize{let p=o.start as usize+2*i;if hash_elem_get(elems,p)==key{return Some(hash_elem_get(elems,p+1));}}
    None
}
