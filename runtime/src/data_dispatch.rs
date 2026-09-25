{
    let instance=data_class(recv,&user_objects,&user_classes);
    let ci=if is_user_class(recv)&&user_classes[user_class_index(recv)].data_members!=V_NIL{Some(user_class_index(recv))}else{instance};
    if let Some(ci)=ci{if receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none(){
        let members=user_classes[ci].data_members;let n=arr_get(&array_objs,as_array(members)).len as usize;
        if hash==937576464||hash==3942119695{
            if argc!=0||kw_raw!=0{raise_arity!(argc,0,0);}
            let mut names=[V_NIL;MAX_REGS];if n>MAX_REGS{return ERR_BASE+28;}
            for i in 0..n{names[i]=array_index(members,i as i64,&array_objs,&array_elems).unwrap();}
            let result=string_result!(array_from_values(&names[..n],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));reg_set(&mut regs,depth,a,result);handled=true;
        }
        if instance.is_some(){
            let owner=user_object_index(recv);
            let initialized=n>0&&ivars[..ivar_count].iter().any(|e|e.obj as usize==owner&&Some(v_symbol(e.hash))==array_index(members,0,&array_objs,&array_elems));
            if matches!(hash,1356724442|770414443){ // values helper / to_h
                if argc!=0||kw_raw!=0{raise_arity!(argc,0,0);}
                let mut values=[V_NIL;MAX_REGS];if n>MAX_REGS{return ERR_BASE+28;}
                for i in 0..n{let key=array_index(members,i as i64,&array_objs,&array_elems).unwrap();values[i]=iv_get(owner,symbol_hash_value(key).unwrap(),&ivars,ivar_count);}
                let result=if hash==770414443{
                    if !initialized{let message=arena_put_lit(b"corrupted data",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(106,message,268);}
                    let result=match hash_new(&regs,depth,0,0,&mut hash_objs,&mut hash_obj_count,&mut hash_elems,&mut hash_elem_used){Some(v)=>v,None=>return ERR_BASE+52};
                    for i in 0..n{let key=array_index(members,i as i64,&array_objs,&array_elems).unwrap();if !hash_store(result,key,values[i],&mut hash_objs,hash_obj_count,&mut hash_elems,&mut hash_elem_used){return ERR_BASE+52;}}result
                }else{string_result!(array_from_values(&values[..if initialized{n}else{0}],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used))};
                reg_set(&mut regs,depth,a,result);handled=true;
            }else if matches!(hash,631699066|3793501593){
                if argc!=1||kw_raw!=0{raise_arity!(argc,1,1);}
                let arg=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                if hash==3793501593{
                    if arg==recv{reg_set(&mut regs,depth,a,recv);frame_pc[depth]=pc as u32;continue;}
                    if data_class(arg,&user_objects,&user_classes)!=Some(ci){string_result!(Err::<Value,i64>(ERR_BASE+268));}
                    if !iv_copy(arg,recv,&mut ivars,&mut ivar_count){return ERR_BASE+114;}
                }else{
                    if !initialized{let message=arena_put_lit(b"corrupted data",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(106,message,268);}
                    if user_objects[owner].frozen{string_result!(Err::<Value,i64>(ERR_BASE+288));}
                    if !is_hash(arg){string_result!(Err::<Value,i64>(ERR_BASE+268));}
                    if hash_get_obj(&hash_objs,as_hash(arg)).len as usize!=n{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    for i in 0..n{
                        let key=array_index(members,i as i64,&array_objs,&array_elems).unwrap();
                        let value=string_result!(data_hash_member(arg,key,&hash_objs,&hash_elems,hash_obj_count).ok_or(ERR_BASE+28));
                        if !iv_set(owner,symbol_hash_value(key).unwrap(),value,&mut ivars,&mut ivar_count){return ERR_BASE+114;}
                    }
                }
                user_objects[owner].frozen=true;reg_set(&mut regs,depth,a,recv);handled=true;
            }
        }
    }}
}
