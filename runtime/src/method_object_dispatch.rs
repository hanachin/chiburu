{
    macro_rules! get_arg {($i:expr)=>{if packed_args{array_index(reg_get(&regs,depth,a+1),$i as i64,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1+$i)}};}
    if matches!(recv,v if v==v_native(6020)||v==v_native(6021))&&hash==H_NEW{let msg=arena_put_lit(b"undefined method new",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(104,msg,26);}
    if matches!(hash,MO___VM_METHOD_LOOKUP|MO___VM_MISSING_METHOD|MO_INSTANCE_METHOD|MO_SINGLETON_METHOD){
        if argc!=1||kw_raw!=0{raise_arity!(argc,1,1);}
        let arg=get_arg!(0);let name=if is_str(arg){proc_name_hash(arg)}else if arg!=V_TRUE{string_result!(symbol_hash_value(arg).ok_or(ERR_BASE+268))}else{string_result!(Err::<u32,i64>(ERR_BASE+268))};
        let unbound=hash==MO_INSTANCE_METHOD;
        let mut key=if is_user_object(recv){let c=user_objects[user_object_index(recv)].class;if c==NO_CLASS{0}else{c+1}}else{collection_class(recv)};
        if is_user_class(recv){key=if unbound{(user_class_index(recv)+1) as ClassKey}else{singleton_key_from_index(user_class_index(recv))};}
        if is_user_sclass(recv)&&unbound{key=singleton_key_from_index(user_sclass_index(recv));}
        let mut resolved=if unbound{if let Some(k)=native_class_key(recv){key=k;method_lookup_exact(&methods,method_count,k,name)}else{method_lookup(&methods,method_count,&user_classes,key,name)}}else{receiver_method(recv,name,&methods,method_count,&user_objects,&user_classes)};
        if hash==MO_SINGLETON_METHOD{resolved=resolved.filter(|m|m.class&SINGLETON_FLAG!=0||(m.class>0&&m.class<=MAX_CLASSES as ClassKey&&user_classes[m.class as usize-1].attached_valid));}
        let mut object=None;
        if hash==MO___VM_MISSING_METHOD{
            object=Some(MethodObject{receiver:recv,owner:reflect_class(recv,&user_objects,&user_classes),name,kind:2,lookup:key,..EMPTY_METHOD_OBJECT});
        }else if let Some(m)=resolved{
            if m.irep!=IREP_UNDEF{
                let owner=string_result!(method_object_owner(m,recv,&mut user_classes,&mut user_class_count));
                object=Some(MethodObject{method:m,receiver:if unbound{V_NIL}else{recv},owner,name,kind:0,unbound,lookup:key});
            }
        }else if hash!=MO_SINGLETON_METHOD{
            let sample=if unbound{if let Some(k)=native_class_key(recv){native_key_sample(k)}else{V_NIL}}else{recv};
            let own_method_class=unbound&&(recv==v_native(6020)||recv==v_native(6021));
            let supported=reflect_builtin(sample,name)||matches!(name,H_PLUS|H_MINUS)&&(is_int(sample)||is_float(sample))||is_method_object(sample)&&matches!(name,2431966415|416126566)||own_method_class&&matches!(name,2431966415|416126566);
            if supported{
                let canonical=if (is_method_object(sample)||own_method_class)&&name==416126566{2431966415}else{name};
                object=Some(MethodObject{receiver:if unbound{V_NIL}else{recv},owner:if own_method_class{recv}else if is_method_object(sample){reflect_class(sample,&user_objects,&user_classes)}else if reflect_builtin(V_SELF,name)&&!native_receiver_key(sample).map_or(false,|k|native_owns(k,name)){v_native(6018)}else if unbound{recv}else{reflect_class(recv,&user_objects,&user_classes)},name,method:Method{hash:canonical,..EMPTY_METHOD},kind:1,unbound,lookup:key,..EMPTY_METHOD_OBJECT});
            }
        }
        let result=if let Some(m)=object{string_result!(method_object_new(m))}else if hash==MO___VM_METHOD_LOOKUP{V_NIL}else{string_result!(Err::<Value,i64>(ERR_BASE+278))};
        reg_set(&mut regs,depth,a,result);handled=true;
    }else if is_method_object(recv){
        if method_object(recv).unbound&&matches!(hash,MO_RECEIVER|MO_UNBIND|MO_TO_PROC|MO_LL|MO_RR){let message=string_result!(method_error_text(recv,hash,false,&user_objects,&user_classes,ireps,ni,len,&mut arena_used_now));raise_vm!(104,message,26);}
        let mut m=method_object(recv);
        if matches!(hash,MO_BIND|MO_BIND_CALL){
            if !m.unbound{let msg=arena_put_lit(b"undefined method bind",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(104,msg,26);}
            if argc<1||(hash==MO_BIND&&(argc!=1||kw_raw!=0)){raise_arity!(argc,1,if hash==MO_BIND{1}else{255});}
            let receiver=get_arg!(0);if !method_object_binding(m,receiver,&user_objects,&user_classes){string_result!(Err::<Value,i64>(ERR_BASE+268));}m.receiver=receiver;m.unbound=false;
            if hash==MO_BIND{let v=string_result!(method_object_new(m));reg_set(&mut regs,depth,a,v);handled=true;}
            else{
                if packed_args{let mut args=[V_NIL;MAX_REGS];if argc>MAX_REGS{return ERR_BASE+28;}for i in 1..argc{args[i-1]=get_arg!(i);}let ar=string_result!(array_from_values(&args[..argc-1],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));reg_set(&mut regs,depth,a+1,ar);}
                else{for i in 0..argc-1+kw_slots{let v=reg_get(&regs,depth,a+2+i);reg_set(&mut regs,depth,a+1+i,v);}pos_slots-=1;}
                argc-=1;hash=MO_CALL;
            }
        }
        if !handled&&matches!(hash,MO_CALL|H_INDEX_GET){
            if m.unbound{let msg=arena_put_lit(b"undefined method call",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(104,msg,26);}
            recv=m.receiver;hash=if m.kind==1{m.method.hash}else{m.name};
            if m.kind==0{forced_method=Some(m.method);}
            if m.kind==2{
                let mut args=[V_NIL;MAX_REGS];if argc+1>=MAX_REGS{return ERR_BASE+28;}args[0]=v_symbol(m.name);
                for i in 0..argc{args[i+1]=if packed_args{array_index(reg_get(&regs,depth,a+1),i as i64,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1+i)};}
                let ar=string_result!(array_from_values(&args[..argc+1],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));
                let mut keywords=[V_NIL;MAX_REGS];for i in 0..kw_slots{keywords[i]=reg_get(&regs,depth,a+1+pos_slots+i);}
                reg_set(&mut regs,depth,a+1,ar);for i in 0..kw_slots{reg_set(&mut regs,depth,a+2+i,keywords[i]);}argc+=1;pos_slots=1;packed_args=true;hash=2090704463;
                forced_method=receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes);
                if forced_method.is_none(){let msg=arena_put_lit(b"undefined method",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(104,msg,26);}
            }
            if m.kind==1 {
                captured_native=true;
                if is_method_object(recv)&&matches!(hash,2431966415|416126566){if argc!=1||kw_raw!=0{raise_arity!(argc,1,1);}let rhs=get_arg!(0);let result=v_bool(is_method_object(rhs)&&method_object_equal(method_object(recv),method_object(rhs)));reg_set(&mut regs,depth,a,result);handled=true;}
                if kwstar {let hv=reg_get(&regs,depth,a+1+pos_slots);if is_hash(hv)&&hash_get_obj(&hash_objs,as_hash(hv)).len==0{kw_raw=0;kwstar=false;kwc=0;}}
                if packed_args {let mut args=[V_NIL;MAX_REGS];if argc>=MAX_REGS{return ERR_BASE+28;}for i in 0..argc{args[i]=get_arg!(i);}let mut keys=[V_NIL;MAX_REGS];for i in 0..kw_slots{keys[i]=reg_get(&regs,depth,a+1+pos_slots+i);}for i in 0..argc{reg_set(&mut regs,depth,a+1+i,args[i]);}for i in 0..kw_slots{reg_set(&mut regs,depth,a+1+argc+i,keys[i]);}packed_args=false;pos_slots=argc;}
            }
            if !handled{reg_set(&mut regs,depth,a,recv);}
        }else if !handled&&!matches!(hash,MO_TO_PROC|MO_LL|MO_RR|MO_METHOD){
            let arg=get_arg!(0);
            let result=match hash{
                MO_UNBIND=>{if argc!=0||kw_raw!=0{raise_arity!(argc,0,0);}m.unbound=true;m.receiver=V_NIL;string_result!(method_object_new(m))},
                MO_OWNER|MO_RECEIVER|MO_NAME|MO_ARITY|MO_PARAMETERS|MO_SOURCE_LOCATION|MO_SUPER_METHOD|MO_CLONE|MO_DUP|MO_INSPECT|MO_TO_S=>{
                    if argc!=0||kw_raw!=0{raise_arity!(argc,0,0);}
                    match hash{
                        MO_OWNER=>m.owner,MO_RECEIVER=>m.receiver,MO_NAME=>v_symbol(m.name),MO_SOURCE_LOCATION=>V_NIL,
                        MO_CLONE|MO_DUP=>string_result!(method_object_new(m)),
                        MO_ARITY=>{let n=if m.kind!=0{-1}else if m.method.irep>=IREP_ATTR_WRITE{-1}else{let ir=irep_get(ireps,m.method.irep as usize);let p=ir.code as usize;let raw=((byte(p+1) as u32)<<16)|((byte(p+2) as u32)<<8)|byte(p+3) as u32;let req=((raw>>18)&31)+((raw>>7)&31);if ((raw>>13)&31)!=0||raw&4096!=0{-(req as i64)-1}else{req as i64}};v_int(n)},
                        MO_PARAMETERS=>{
                            if m.kind==0&&m.method.irep>=IREP_ATTR_WRITE{string_result!(array_from_values(&[],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used))}
                            else if m.kind==0{let p=v_closure(m.method.irep as usize,0,0,0,true,false);string_result!(proc_parameters(p,irep_get(ireps,m.method.irep as usize),ireps,ni,len,&mut arena_used_now,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used))}
                            else{let pair=string_result!(array_from_values(&[v_symbol(3938270615)],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));string_result!(array_from_values(&[pair],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used))}
                        },
                        MO_SUPER_METHOD=>{
                            if m.kind==0{if let Some(next)=method_lookup_after(&methods,method_count,&user_classes,m.lookup,m.method.class,m.name){m.method=next;m.owner=string_result!(method_object_owner(next,m.receiver,&mut user_classes,&mut user_class_count));string_result!(method_object_new(m))}else{V_NIL}}else{V_NIL}
                        },
                        _=>{
                            let mut out=string_result!(arena_put_lit(if m.unbound{b"#<UnboundMethod: "}else{b"#<Method: "},&mut arena_used_now).ok_or(ERR_BASE+272));
                            let owner=if is_user_class(m.owner){class_text(user_class_index(m.owner),&user_classes,ireps,ni,len,&mut arena_used_now,0)}else{arena_put_lit(b"Object",&mut arena_used_now)};
                            let owner=string_result!(owner.ok_or(ERR_BASE+272));let sep=string_result!(arena_put_lit(b"#",&mut arena_used_now).ok_or(ERR_BASE+272));let name=string_result!(symbol_name_by_hash(ireps,ni,m.name,len).ok_or(ERR_BASE+272));let end=string_result!(arena_put_lit(b">",&mut arena_used_now).ok_or(ERR_BASE+272));
                            for v in [owner,sep,name,end]{out=string_result!(str_concat(out,v,&mut arena_used_now).ok_or(ERR_BASE+272));}out
                        }
                    }
                },
                2431966415|416126566|2428715011=>{if argc!=1||kw_raw!=0{raise_arity!(argc,1,1);}v_bool((is_method_object(arg)&&method_object_equal(m,method_object(arg)))^(hash==2428715011))},
                _=>V_UNWIND
            };
            if result!=V_UNWIND{reg_set(&mut regs,depth,a,result);handled=true;}
        }
    }
}
