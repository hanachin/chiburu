{
    if argc==0{raise_arity!(argc,1,255);}
    let mut values=[V_NIL;MAX_REGS];
    if argc>MAX_REGS{string_result!(Err::<Value,i64>(ERR_BASE+28));}
    for i in 0..argc{values[i]=if packed_args{array_index(reg_get(&regs,depth,a+1),i as i64,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1+i)};}
    let mut start=0;
    if argc>0&&(is_str(values[0])||values[0]==V_NIL){
        start=1;
        if is_str(values[0]){
            let name=values[0];
            if str_len(name)==0||!str_byte(name,0).is_ascii_uppercase()||(1..str_len(name)).any(|i|{let b=str_byte(name,i);!(b.is_ascii_alphanumeric()||b==b'_')}){
                let msg=arena_put_lit(b"invalid struct name",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(105,msg,284);
            }
            class.hash=struct_name_hash(name).unwrap();class.namespace=(struct_base+1) as ClassKey;
            if !constant_set(&mut constants,&mut constant_count,class.namespace,class.hash,v_user_class(ci)){return ERR_BASE+114;}
        }
    }
    for i in start..argc{
        let mh=string_result!(struct_name_hash(values[i]).ok_or(ERR_BASE+268));
        for j in start..i{if values[j]==v_symbol(mh){string_result!(Err::<Value,i64>(ERR_BASE+28));}}
        // Keep names available for members/inspect, including String member names.
        if is_str(values[i]){string_result!(intern_value(values[i],ireps,ni,len));}
        values[i]=v_symbol(mh);
    }
    class.struct_members=string_result!(array_from_values(&values[start..argc],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));
    if kw_raw!=0{
        let opts=if kwstar{reg_get(&regs,depth,a+1+pos_slots)}else{match hash_new(&regs,depth,a+1+pos_slots,kwc,&mut hash_objs,&mut hash_obj_count,&mut hash_elems,&mut hash_elem_used){Some(v)=>v,None=>return ERR_BASE+52}};
        let value=hash_lookup(opts,v_symbol(H_STRUCT_KEYWORD_INIT),&hash_objs,&hash_elems,hash_obj_count).unwrap_or(V_NIL);
        class.struct_keywords=if value==V_FALSE{2}else if value==V_NIL{0}else{1};
    }
}
