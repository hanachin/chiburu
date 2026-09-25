{
    if kw_raw!=0{raise_arity!(argc,0,255);}
    let mut names=[V_NIL;MAX_REGS];if argc>MAX_REGS{raise_arity!(argc,0,MAX_REGS);}
    for i in 0..argc{
        let value=if packed_args{array_index(reg_get(&regs,depth,a+1),i as i64,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1+i)};
        let symbol=if is_str(value){string_result!(intern_value(value,ireps,ni,len))}else if value!=V_TRUE&&symbol_hash_value(value).is_some(){value}else{string_result!(Err::<Value,i64>(ERR_BASE+268))};
        if names[..i].contains(&symbol){let msg=arena_put_lit(b"duplicate member",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(101,msg,28);}
        names[i]=symbol;
    }
    class.data_members=string_result!(array_from_values(&names[..argc],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));
    for name in &names[..argc]{
        if method_count>=MAX_METHODS{return ERR_BASE+36;}
        let mut m=EMPTY_METHOD;m.class=(ci+1) as ClassKey;m.hash=symbol_hash_value(*name).unwrap();m.irep=IREP_ATTR;m.attr_ivar=m.hash;
        m.origin_class=m.class;m.origin_hash=m.hash;
        meth_set(&mut methods,method_count,m);method_count+=1;
    }
}
