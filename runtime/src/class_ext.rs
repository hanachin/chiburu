#[cfg(any(op_class_subclasses,op_class_attached_object,op_class_singleton_query,op_class_exec,op_module_exec,op_class_lt,op_class_le,op_class_gt,op_class_ge,op_class_cmp))]
fn class_ext_receiver(v:Value)->bool {
    is_user_class(v)||is_user_sclass(v)||(is_native(v)&&((6000..6020).contains(&native_id(v))||(100..122).contains(&native_id(v))||native_id(v)==N_OBJECT_CLASS||native_id(v)==18))
}
#[cfg(any(op_class_subclasses,op_class_lt,op_class_le,op_class_gt,op_class_ge,op_class_cmp))]
fn class_ext_parent(v:Value,classes:&[UserClass;MAX_CLASSES])->Value {
    if is_user_sclass(v){let c=classes[user_sclass_index(v)];return if c.parent!=0{v_user_sclass((c.parent-1) as usize)}else{v_native(6011)};}
    if is_user_class(v){let c=classes[user_class_index(v)];return if c.is_module!=0{V_NIL}else if c.parent!=0{v_user_class((c.parent-1) as usize)}else if c.native_base!=0&&{#[cfg(op_native_class_copy)]{!c.copied_native}#[cfg(not(op_native_class_copy))]{true}}{v_native(6000+c.native_base as u64)}else{v_native(N_OBJECT_CLASS)};}
    let id=native_id(v);let p=match id{18|6018=>0,6000|6001=>6019,6011=>6012,100|115=>107,104=>105,110=>103,111|121=>108,114=>109,116|119=>115,120=>101,107=>N_OBJECT_CLASS,101..=121=>100,x if x==N_OBJECT_CLASS=>18,_=>N_OBJECT_CLASS};
    if p==0{V_NIL}else{v_native(p)}
}
#[cfg(any(op_class_lt,op_class_le,op_class_gt,op_class_ge,op_class_cmp))]
fn class_ext_below(a:Value,b:Value,classes:&[UserClass;MAX_CLASSES])->bool {
    if is_user_class(a)||is_user_sclass(a){
        let key=if is_user_class(a){(user_class_index(a)+1) as ClassKey}else{singleton_key_from_index(user_sclass_index(a))};
        let mut chain=[0 as ClassKey;MAX_LOOKUP_CHAIN];let n=build_lookup_chain(classes,key,&mut chain).unwrap_or(0);
        if is_user_class(b)&&chain[..n].contains(&((user_class_index(b)+1) as ClassKey)){return true;}
        if is_user_sclass(b)&&chain[..n].contains(&singleton_key_from_index(user_sclass_index(b))){return true;}
    }
    let mut v=a;
    for _ in 0..MAX_LOOKUP_CHAIN{if v==b{return true;}v=class_ext_parent(v,classes);if v==V_NIL{break;}}
    false
}
#[cfg(any(op_class_lt,op_class_le,op_class_gt,op_class_ge,op_class_cmp))]
fn class_ext_compare(a:Value,b:Value,h:u32,classes:&[UserClass;MAX_CLASSES])->Result<Value,i64>{
    if !class_ext_receiver(b){return if h==218746724{Ok(V_NIL)}else{Err(ERR_BASE+268)};}
    let cmp=if a==b{Some(0)}else if class_ext_below(a,b,classes){Some(-1)}else if class_ext_below(b,a,classes){Some(1)}else{None};
    Ok(match cmp{None=>V_NIL,Some(n)=>if h==218746724{v_int(n)}else{v_bool(match h{957132539=>n<0,2499223986=>n<=0,990687777=>n>0,_=>n>=0})}})
}
