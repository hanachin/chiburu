{
    // The original C constructor bypasses the default initialize. In particular,
    // custom initialize starts without member storage; super then rejects it.
    let values=reg_get(&regs,depth,a+1);let members=user_classes[ci].data_members;
    let n=arr_get(&array_objs,as_array(members)).len as usize;
    for i in 0..n{
        let key=array_index(members,i as i64,&array_objs,&array_elems).unwrap();
        let value=data_hash_member(values,key,&hash_objs,&hash_elems,hash_obj_count).unwrap_or(V_NIL);
        if !iv_set(user_object_index(obj),symbol_hash_value(key).unwrap(),value,&mut ivars,&mut ivar_count){return ERR_BASE+114;}
    }
    user_objects[user_object_index(obj)].frozen=true;
    reg_set(&mut regs,depth,a,obj);frame_pc[depth]=pc as u32;continue;
}
