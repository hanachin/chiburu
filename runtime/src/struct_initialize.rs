{
    let class=user_classes[ci];let members=class.struct_members;let n=arr_get(&array_objs,as_array(members)).len as usize;
    let mut args=[V_NIL;MAX_REGS];if argc>MAX_REGS{string_result!(Err::<Value,i64>(ERR_BASE+28));}
    for i in 0..argc{args[i]=if packed_args{array_index(reg_get(&regs,depth,a+1),i as i64,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1+i)};}
    let mut count=argc;
    if kw_raw!=0{
        if count>=MAX_REGS{string_result!(Err::<Value,i64>(ERR_BASE+28));}
        args[count]=if kwstar{reg_get(&regs,depth,a+1+pos_slots)}else{match hash_new(&regs,depth,a+1+pos_slots,kwc,&mut hash_objs,&mut hash_obj_count,&mut hash_elems,&mut hash_elem_used){Some(v)=>v,None=>return ERR_BASE+52}};count+=1;
    }
    let keyword=class.struct_keywords!=2 && count==1 && is_hash(args[0]);
    if class.struct_keywords==1 && count!=0 && !keyword{string_result!(Err::<Value,i64>(ERR_BASE+28));}
    if !keyword&&count>n{string_result!(Err::<Value,i64>(ERR_BASE+28));}
    if keyword{
        let kv=hash_get_obj(&hash_objs,as_hash(args[0]));let mut unknown=V_NIL;
        for i in 0..kv.len as usize{
            let key=hash_elem_get(&hash_elems,kv.start as usize+2*i);
            let known=(0..n).any(|j|array_index(members,j as i64,&array_objs,&array_elems)==Some(key));
            if !known{
                let name=match struct_name_hash(key).and_then(|h|symbol_name_by_hash(ireps,ni,h,len)){Some(v)=>v,None=>arena_put_lit(b"?",&mut arena_used_now).unwrap_or(V_NIL)};
                if unknown==V_NIL{unknown=arena_put_lit(b"unknown keywords: ",&mut arena_used_now).unwrap_or(V_NIL);}else{let sep=arena_put_lit(b", ",&mut arena_used_now).unwrap_or(V_NIL);unknown=str_concat(unknown,sep,&mut arena_used_now).unwrap_or(V_NIL);}
                unknown=str_concat(unknown,name,&mut arena_used_now).unwrap_or(V_NIL);
            }
        }
        if unknown!=V_NIL{raise_vm!(101,unknown,28);}
    }
    for i in 0..n{
        let key=array_index(members,i as i64,&array_objs,&array_elems).unwrap_or(V_NIL);
        let value=if keyword{hash_lookup(args[0],key,&hash_objs,&hash_elems,hash_obj_count).unwrap_or(V_NIL)}else if i<count{args[i]}else{V_NIL};
        if !iv_set(user_object_index(obj),symbol_hash_value(key).unwrap(),value,&mut ivars,&mut ivar_count){return ERR_BASE+114;}
    }
}
