{
    // mruby Data.new validates all fields before calling an overridden
    // initialize, and passes that method one positional Hash.
    let members=user_classes[ci].data_members;let n=arr_get(&array_objs,as_array(members)).len as usize;
    let values=if kw_raw!=0{
        if argc!=0{raise_arity!(argc,0,0);}
        if kwstar{reg_get(&regs,depth,a+1+pos_slots)}else{match hash_new(&regs,depth,a+1+pos_slots,kwc,&mut hash_objs,&mut hash_obj_count,&mut hash_elems,&mut hash_elem_used){Some(v)=>v,None=>return ERR_BASE+52}}
    }else{
        if argc!=n{raise_arity!(argc,n,n);}
        let result=match hash_new(&regs,depth,0,0,&mut hash_objs,&mut hash_obj_count,&mut hash_elems,&mut hash_elem_used){Some(v)=>v,None=>return ERR_BASE+52};
        for i in 0..n{
            let key=array_index(members,i as i64,&array_objs,&array_elems).unwrap();
            let value=if packed_args{array_index(reg_get(&regs,depth,a+1),i as i64,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1+i)};
            if !hash_store(result,key,value,&mut hash_objs,hash_obj_count,&mut hash_elems,&mut hash_elem_used){return ERR_BASE+52;}
        }
        result
    };
    if !is_hash(values){string_result!(Err::<Value,i64>(ERR_BASE+268));}
    if hash_get_obj(&hash_objs,as_hash(values)).len as usize!=n{string_result!(Err::<Value,i64>(ERR_BASE+28));}
    for i in 0..n{let key=array_index(members,i as i64,&array_objs,&array_elems).unwrap();if data_hash_member(values,key,&hash_objs,&hash_elems,hash_obj_count).is_none(){string_result!(Err::<Value,i64>(ERR_BASE+28));}}
    reg_set(&mut regs,depth,a+1,values);argc=1;packed_args=false;pos_slots=1;kw_raw=0;kwc=0;kwstar=false;
}
