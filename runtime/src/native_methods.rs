// Keys 64..83 are disjoint from user class and singleton method owners.
// Runtime entries share MAX_METHODS; 250=alias, 251=removed, 252=undefined.
fn native_class_key(v:Value)->Option<ClassKey>{
    if v==v_native(N_OBJECT_CLASS){Some(NATIVE_CLASS_FLAG|13)}else if is_native(v)&&(6000..6020).contains(&native_id(v)){Some(NATIVE_CLASS_FLAG|((native_id(v)-6000) as ClassKey))}else{None}
}
fn native_receiver_key(v:Value)->Option<ClassKey>{
    if is_int(v){return Some(NATIVE_CLASS_FLAG|0);}
    #[cfg(op_float)] if is_float(v){return Some(NATIVE_CLASS_FLAG|1);}
    if is_str(v){Some(NATIVE_CLASS_FLAG|2)}else if matches!(v,V_NIL|V_TRUE|V_FALSE){Some(NATIVE_CLASS_FLAG|if v==V_NIL{6}else if v==V_TRUE{7}else{8})}else if symbol_hash_value(v).is_some(){Some(NATIVE_CLASS_FLAG|3)}else if is_array(v){Some(NATIVE_CLASS_FLAG|4)}else if is_hash(v){Some(NATIVE_CLASS_FLAG|5)}else{None}
}
fn native_key_sample(key:ClassKey)->Value{
    #[cfg(op_float)] if key==(NATIVE_CLASS_FLAG|1){return v_float(0);}
    match key{key if key==NATIVE_CLASS_FLAG=>v_int(0),key if key==(NATIVE_CLASS_FLAG|2)=>v_str(false,0,0),key if key==(NATIVE_CLASS_FLAG|3)=>v_symbol(1),key if key==(NATIVE_CLASS_FLAG|4)=>TAG_ARRAY,key if key==(NATIVE_CLASS_FLAG|5)=>TAG_HASH,key if key==(NATIVE_CLASS_FLAG|6)=>V_NIL,key if key==(NATIVE_CLASS_FLAG|7)=>V_TRUE,key if key==(NATIVE_CLASS_FLAG|8)=>V_FALSE,_=>V_SELF}
}
fn native_owns(key:ClassKey,h:u32)->bool{
    if key==(NATIVE_CLASS_FLAG|18){return reflect_builtin(V_SELF,h);}
    if matches!(key, k if k==(NATIVE_CLASS_FLAG|13) || k==(NATIVE_CLASS_FLAG|11) || k==(NATIVE_CLASS_FLAG|12) || k==(NATIVE_CLASS_FLAG|19)){return false;}
    let own=reflect_builtin(native_key_sample(key),h);
    // Primitive to_s/inspect implementations override Kernel's versions.
    own&&(!reflect_builtin(V_SELF,h)||matches!(h,H_TO_S|211395095))
}
fn native_method_resolve(key:ClassKey,h:u32,methods:&[Method;MAX_METHODS],n:usize)->Option<(ClassKey,u32)>{
    if let Some(m)=method_lookup_exact(methods,n,key,h){
        if m.irep==IREP_UNDEF{return None;}if m.irep==IREP_NATIVE_ALIAS{return Some((m.origin_class,m.origin_hash));}
    }else if native_owns(key,h){return Some((key,h));}
    if key!=(NATIVE_CLASS_FLAG|18){
        if let Some(m)=method_lookup_exact(methods,n,NATIVE_CLASS_FLAG|18,h){if m.irep==IREP_NATIVE_ALIAS{return Some((m.origin_class,m.origin_hash));}return None;}
        if reflect_builtin(V_SELF,h){return Some((NATIVE_CLASS_FLAG|18,h));}
    }
    None
}
