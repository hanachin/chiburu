fn definition_namespace(base:Value,current:ClassKey)->ClassKey{
    if is_user_class(base){(user_class_index(base)+1) as ClassKey}else if base==v_native(N_OBJECT_CLASS){0}else{current}
}
#[cfg(op_const_store)] #[derive(Copy,Clone)]
struct ConstantEntry{scope:ClassKey,hash:u32,value:Value}
#[cfg(op_const_store)] const EMPTY_CONSTANT:ConstantEntry=ConstantEntry{scope:0,hash:0,value:V_NIL};
#[cfg(op_const_store)] fn constant_get(entries:&[ConstantEntry;32],n:usize,scope:ClassKey,hash:u32)->Option<Value>{
    for e in &entries[..n]{if e.scope==scope&&e.hash==hash{return Some(e.value);}}None
}
#[cfg(op_const_store)] fn constant_set(entries:&mut[ConstantEntry;32],n:&mut usize,scope:ClassKey,hash:u32,value:Value)->bool{
    for e in &mut entries[..*n]{if e.scope==scope&&e.hash==hash{e.value=value;return true;}}
    if *n==entries.len(){return false;}entries[*n]=ConstantEntry{scope,hash,value};*n+=1;true
}

#[cfg(op_reflect)]
fn class_text(ci:usize,classes:&[UserClass;MAX_CLASSES],ireps:&[Irep;MAX_IREPS],ni:usize,len:usize,arena:&mut usize,depth:usize)->Option<Value>{
    if depth>=MAX_CLASSES{return None;}let c=classes[ci];
    let name=if c.hash!=0{symbol_name_by_hash(ireps,ni,c.hash,len)?}else{
        let prefix=arena_put_lit(if {#[cfg(op_mixin)]{c.is_module!=0}#[cfg(not(op_mixin))]{false}}{b"#<Module:0x"}else{b"#<Class:0x"},arena)?;let hex=b"0123456789abcdef";let bytes=[hex[((ci+1)>>4)&15],hex[(ci+1)&15],b'>'];let suffix=arena_put_bytes(bytes.as_ptr(),bytes.len(),arena)?;str_concat(prefix,suffix,arena)?
    };
    if c.namespace==0{return Some(name);}let parent=class_text(c.namespace as usize-1,classes,ireps,ni,len,arena,depth+1)?;let sep=arena_put_lit(b"::",arena)?;let prefix=str_concat(parent,sep,arena)?;str_concat(prefix,name,arena)
}
