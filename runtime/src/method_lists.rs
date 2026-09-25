// Visibility follows mruby-metaprog: methods/instance_methods exclude private.
fn method_list_enabled(h:u32)->bool{
    #[cfg(op_method_list_methods)] if h==3794026105{return true;}
    #[cfg(op_method_list_private_methods)] if h==1070925181{return true;}
    #[cfg(op_method_list_protected_methods)] if h==99487816{return true;}
    #[cfg(op_method_list_public_methods)] if h==806434369{return true;}
    #[cfg(op_method_list_singleton_methods)] if h==67204871{return true;}
    #[cfg(op_method_list_instance_methods)] if h==2949741687{return true;}
    #[cfg(op_method_list_private_instance_methods)] if h==2969719611{return true;}
    #[cfg(op_method_list_protected_instance_methods)] if h==438011676{return true;}
    #[cfg(op_method_list_public_instance_methods)] if h==2201924559{return true;}
    false
}
fn method_list_kind(h:u32)->Option<(bool,u8)>{
    match h {
        3794026105=>Some((false,3)), 806434369=>Some((false,0)),
        1070925181=>Some((false,1)), 99487816=>Some((false,2)),
        67204871=>Some((false,4)), 2949741687=>Some((true,3)),
        2201924559=>Some((true,0)), 2969719611=>Some((true,1)),
        438011676=>Some((true,2)), _=>None
    }
}
fn list_visibility(actual:u8,want:u8)->bool{if want==3{actual!=1}else{actual==if want==4{0}else{want}}}
fn native_method_visibility(h:u32)->u8{
    if matches!(h,3465713227|1234590049|2090704463|3518072525|3142654947|4225434523|884374535|3888961681|2164427689){1}else{0}
}
fn native_sample(id:u64)->Value{
    #[cfg(op_float)] if id==6001{return v_float(0);}
    #[cfg(op_range)] if id==6010{return v_native(N_RANGE_BASE);}
    match id {6000=>v_int(0),6002=>v_str(false,0,0),6003=>v_symbol(1),6004=>TAG_ARRAY,6005=>TAG_HASH,6006=>V_NIL,6007=>V_TRUE,6008=>V_FALSE,6009=>TAG_PROC,_=>V_SELF}
}
fn method_list(recv:Value,hash:u32,inherit:bool,methods:&[Method;MAX_METHODS],n:usize,objects:&[UserObject;MAX_OBJECTS],classes:&[UserClass;MAX_CLASSES],out:&mut ArrayValues)->Result<usize,i64>{
    let (instance,visibility)=method_list_kind(hash).unwrap();let singleton=visibility==4;
    let mut chain=[0 as ClassKey;MAX_LOOKUP_CHAIN];let mut count=0;let mut sample=recv;let mut native=false;let mut native_own=false;
    if instance {
        if is_user_class(recv){
            let ci=user_class_index(recv);let key=(ci+1) as ClassKey;
            if inherit{count=build_lookup_chain(classes,key,&mut chain).ok_or(ERR_BASE+130)?;}else{chain[0]=key;count=1;}
            if classes[ci].is_module!=0 {if count>0&&chain[count-1]==0{count-=1;}}
            else if inherit{native=true;sample=if classes[ci].native_base!=0{native_sample(6000+classes[ci].native_base as u64)}else{V_SELF};}
        }else if is_user_sclass(recv){
            let key=singleton_key_from_index(user_sclass_index(recv));if inherit{count=build_lookup_chain(classes,key,&mut chain).ok_or(ERR_BASE+130)?;native=true;sample=v_native(6011);}else{chain[0]=key;count=1;}
        }else if recv==v_native(N_OBJECT_CLASS)||(is_native(recv)&&(6000..6020).contains(&native_id(recv))){
            sample=native_sample(native_id(recv));native=true;native_own=!inherit&&recv!=v_native(6018);
            if inherit||recv==v_native(6018){count=build_lookup_chain(classes,0,&mut chain).ok_or(ERR_BASE+130)?;}
        }else{return Err(ERR_BASE+268);}
    }else if is_user_class(recv){
        let key=singleton_key_from_index(user_class_index(recv));
        if inherit{count=build_lookup_chain(classes,key,&mut chain).ok_or(ERR_BASE+130)?;}else{chain[0]=key;count=1;}
        if singleton&&count>0&&chain[count-1]==0{count-=1;}
        native=inherit&&!singleton;
    }else{
        // Legacy SDEF slots and attached singleton classes are both part of lookup.
        if is_user_object(recv){let key=object_singleton_key(user_object_index(recv));if methods[..n].iter().any(|m|m.class==key){chain[count]=key;count+=1;}}
        let attached=classes.iter().position(|c|c.attached_valid&&c.attached==recv);
        if let Some(ci)=attached{
            let mut rest=[0 as ClassKey;MAX_LOOKUP_CHAIN];let rc=if inherit{build_lookup_chain(classes,(ci+1) as ClassKey,&mut rest).ok_or(ERR_BASE+130)?}else{rest[0]=(ci+1) as ClassKey;1};
            for &owner in &rest[..rc]{
                if singleton&&(owner==0||(owner as usize<=MAX_CLASSES&&classes[owner as usize-1].is_module==0&&!classes[owner as usize-1].attached_valid)){break;}
                if count>=chain.len(){return Err(ERR_BASE+130);}chain[count]=owner;count+=1;
            }
            native=inherit&&!singleton;
        }else if !singleton&&(inherit||count==0){
            let key=if is_user_object(recv){let c=objects[user_object_index(recv)].class;if c==NO_CLASS{0}else{c+1}}else{collection_class(recv)};
            let mut rest=[0 as ClassKey;MAX_LOOKUP_CHAIN];let rc=if inherit{build_lookup_chain(classes,key,&mut rest).ok_or(ERR_BASE+130)?}else if key==0{0}else{rest[0]=key;1};
            for &owner in &rest[..rc]{if count>=chain.len(){return Err(ERR_BASE+130);}chain[count]=owner;count+=1;}
            native=inherit||key==0;native_own=!inherit;
        }
    }
    let mut seen=[0u32;MAX_METHODS];let mut ns=0;let mut used=0;
    for &owner in &chain[..count]{
        for m in &methods[..n]{
            // mruby filters visibility before deduplicating, including undef entries.
            if m.class!=owner||!list_visibility(m.visibility,visibility)||seen[..ns].contains(&m.hash){continue;}
            seen[ns]=m.hash;ns+=1;
            if m.irep==IREP_UNDEF&&!singleton{continue;}
            if !out.reserve(used+1){return Err(ERR_BASE+141);}out[used]=v_symbol(m.hash);used+=1;
        }
    }
    #[cfg(op_native_methods)] let native_key=if instance{native_class_key(recv)}else{native_receiver_key(recv)};
    #[cfg(op_native_methods)] if native&&!singleton{if let Some(owner)=native_key{
        for m in &methods[..n]{
            if m.class!=owner||m.irep!=IREP_NATIVE_ALIAS||!list_visibility(m.visibility,visibility)||seen[..ns].contains(&m.hash){continue;}
            seen[ns]=m.hash;ns+=1;if !out.reserve(used+1){return Err(ERR_BASE+141);}out[used]=v_symbol(m.hash);used+=1;
        }
    }}
    if native&&!singleton{
        for &(h,_,_) in METHOD_NAMES{
            #[cfg(op_native_methods)] if let Some(owner)=native_key{if method_lookup_exact(methods,n,owner,h).is_some(){
                if native_own||native_method_resolve(owner,h,methods,n).is_none(){continue;}
            }}
            if seen[..ns].contains(&h)||!list_visibility(native_method_visibility(h),visibility)||!listed_builtin(sample,h){continue;}
            // A primitive class owns its specific methods; Object supplies common ones.
            if native_own&&reflect_builtin(V_SELF,h)&&!(sample!=V_SELF&&matches!(h,H_TO_S|211395095)){continue;}
            if !out.reserve(used+1){return Err(ERR_BASE+141);}out[used]=v_symbol(h);used+=1;
        }
    }
    Ok(used)
}

// Reflection must not advertise internal Ruby bodies discarded by core selection.
fn listed_builtin(v:Value,h:u32)->bool{
    if !reflect_builtin(v,h){return false;}
    if is_array(v){if let Some((i,_,_))=array_ext_core(h){return core_index(i)!=usize::MAX;}}
    if is_hash(v){if let Some((i,_,_))=hash_ext_core(h){return core_index(i)!=usize::MAX;}}
    if is_str(v){if let Some((i,_,_))=string_ext_core(h){return core_index(i)!=usize::MAX;}}
    if is_array(v)||is_hash(v)||is_range(v){if let Some((i,_,_))=enum_ext_core(h){return core_index(i)!=usize::MAX;}}
    if is_array(v){
        let i=match h {
            H_EACH=>Some(0),H_MAP=>Some(2),H_SUM=>Some(3),H_COUNT=>Some(4),H_FIND=>Some(5),H_REDUCE=>Some(6),
            3820294696=>Some(8),297952813=>Some(9),515284001=>Some(10),4161110902=>Some(11),3376076060=>Some(12),3438994214=>Some(13),69978321=>Some(14),1737231443=>Some(15),2705491686=>Some(16),619415872=>Some(17),2234829510=>Some(18),3641267209=>Some(19),3146786769=>Some(20),2642354096|713507632=>Some(21),2614720443=>Some(22),4124019837=>Some(23),2704835779=>Some(24),558918661=>Some(25),2509913260=>Some(26),2163036624=>Some(27),151693739=>Some(28),2901030523=>Some(29),1740784714=>Some(30),_=>None
        };if let Some(i)=i{return core_index(i)!=usize::MAX;}
    }
    if is_int(v)&&h==H_TIMES{return core_index(1)!=usize::MAX;}
    if h==H_LOOP{return core_index(7)!=usize::MAX;}
    true
}
