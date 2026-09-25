{
    let instance=struct_class(recv,&user_objects,&user_classes);
    let ci=if is_user_class(recv)&&user_classes[user_class_index(recv)].struct_members!=V_NIL{Some(user_class_index(recv))}else{instance};
    if let Some(ci)=ci{if receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none(){
        let members=user_classes[ci].struct_members;let n=arr_get(&array_objs,as_array(members)).len as usize;
        if hash==H_STRUCT_MEMBERS{
            if argc!=0||kw_raw!=0{raise_arity!(argc,0,0);}
            let mut values=[V_NIL;MAX_REGS];if n>MAX_REGS{return ERR_BASE+28;}
            for i in 0..n{values[i]=array_index(members,i as i64,&array_objs,&array_elems).unwrap_or(V_NIL);}
            let value=string_result!(array_from_values(&values[..n],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));reg_set(&mut regs,depth,a,value);handled=true;
        }
        if let Some(_)=instance{
            let owner=user_object_index(recv);
            let arg=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
            if matches!(hash,HASH_SIZE|HASH_LENGTH){
                if argc!=0||kw_raw!=0{raise_arity!(argc,0,0);}reg_set(&mut regs,depth,a,v_int(n as i64));handled=true;
            }else if hash==H_STRUCT_TEXT{
                if argc!=1||!is_int(arg){raise_arity!(argc,1,1);}
                let text:&[u8]=match as_int(arg){0=>b"#<struct ",1=>b"...>",2=>b", ",3=>b"=",_=>b">"};
                let value=string_result!(arena_put_lit(text,&mut arena_used_now).ok_or(ERR_BASE+272));reg_set(&mut regs,depth,a,value);handled=true;
            }else if hash==H_STRUCT_INSPECTING{
                if argc!=1{raise_arity!(argc,1,1);}let old=struct_inspecting[owner];struct_inspecting[owner]=arg==V_TRUE;reg_set(&mut regs,depth,a,v_bool(old));handled=true;
            }else if matches!(hash,H_STRUCT_TO_A|H_STRUCT_VALUES|H_STRUCT_TO_H){
                if argc!=0||kw_raw!=0{raise_arity!(argc,0,0);}
                let mut values=[V_NIL;MAX_REGS];if n>MAX_REGS{return ERR_BASE+28;}
                for i in 0..n{let key=array_index(members,i as i64,&array_objs,&array_elems).unwrap();values[i]=iv_get(owner,symbol_hash_value(key).unwrap(),&ivars,ivar_count);}
                let value=if hash==H_STRUCT_TO_H{
                    let result=match hash_new(&regs,depth,0,0,&mut hash_objs,&mut hash_obj_count,&mut hash_elems,&mut hash_elem_used){Some(v)=>v,None=>return ERR_BASE+52};
                    for i in 0..n{let key=array_index(members,i as i64,&array_objs,&array_elems).unwrap();if !hash_store(result,key,values[i],&mut hash_objs,hash_obj_count,&mut hash_elems,&mut hash_elem_used){return ERR_BASE+52;}}result
                }else{string_result!(array_from_values(&values[..n],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used))};
                reg_set(&mut regs,depth,a,value);handled=true;
            }else if hash==H_STRUCT_INITIALIZE_COPY{
                if argc!=1||kw_raw!=0{raise_arity!(argc,1,1);}
                if struct_class(arg,&user_objects,&user_classes)!=Some(ci){string_result!(Err::<Value,i64>(ERR_BASE+268));}
                if user_objects[owner].frozen{string_result!(Err::<Value,i64>(ERR_BASE+288));}
                if !iv_copy(arg,recv,&mut ivars,&mut ivar_count){return ERR_BASE+114;}reg_set(&mut regs,depth,a,recv);handled=true;
            }else{
                let indexed=hash==H_INDEX_GET||hash==H_INDEX_SET;let mut index=None;let mut writer=hash==H_INDEX_SET;
                if indexed{
                    let required=if writer{2}else{1};if argc!=required||kw_raw!=0{raise_arity!(argc,required,required);}
                    if is_int(arg){let mut i=as_int(arg);if i<0{i+=n as i64;}if i<0||i>=n as i64{let msg=arena_put_lit(b"offset outside struct",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(108,msg,277);}index=Some(i as usize);}
                    else{let mh=string_result!(struct_name_hash(arg).ok_or(ERR_BASE+268));for i in 0..n{if array_index(members,i as i64,&array_objs,&array_elems)==Some(v_symbol(mh)){index=Some(i);break;}}if index.is_none(){let msg=arena_put_lit(b"no member in struct",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(105,msg,284);}}
                }else{
                    for i in 0..n{let mh=symbol_hash_value(array_index(members,i as i64,&array_objs,&array_elems).unwrap()).unwrap();if hash==mh||hash==(mh^b'=' as u32).wrapping_mul(16777619){index=Some(i);writer=hash!=mh;break;}}
                }
                if let Some(i)=index{
                    if !indexed{let required=if writer{1}else{0};if argc!=required||kw_raw!=0{raise_arity!(argc,required,required);}}
                    let mh=symbol_hash_value(array_index(members,i as i64,&array_objs,&array_elems).unwrap()).unwrap();
                    let value=if writer{
                        if user_objects[owner].frozen{string_result!(Err::<Value,i64>(ERR_BASE+288));}
                        let value=if indexed{if packed_args{array_index(reg_get(&regs,depth,a+1),1,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+2)}}else{arg};
                        if !iv_set(owner,mh,value,&mut ivars,&mut ivar_count){return ERR_BASE+114;}value
                    }else{iv_get(owner,mh,&ivars,ivar_count)};
                    reg_set(&mut regs,depth,a,value);handled=true;
                }
            }
        }
    }}
}
