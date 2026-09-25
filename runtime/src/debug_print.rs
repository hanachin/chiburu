// Bounded standard-edge-style p formatting. One output record is committed atomically.
fn debug_bytes(src:&[u8],out:&mut[u8;4096],used:&mut usize)->Result<(),i64>{
    if *used+src.len()>out.len(){return Err(ERR_BASE+276);}
    out[*used..*used+src.len()].copy_from_slice(src);*used+=src.len();Ok(())
}
fn debug_string(v:Value,out:&mut[u8;4096],used:&mut usize)->Result<(),i64>{
    for i in 0..str_len(v){debug_bytes(&[str_byte(v,i)],out,used)?;}Ok(())
}
fn debug_format(objects:&[UserObject;MAX_OBJECTS],classes:&[UserClass;MAX_CLASSES],v:Value,out:&mut[u8;4096],used:&mut usize,ancestors:u32,objs:&ArrayObjects,elems:&ArrayValues,ireps:&[Irep;MAX_IREPS],ni:usize,len:usize,arena:&mut usize)->Result<(),i64>{
    if v==V_NIL{return debug_bytes(b"nil",out,used);}
    if v==V_TRUE{return debug_bytes(b"true",out,used);}
    if v==V_FALSE{return debug_bytes(b"false",out,used);}
    if is_int(v){
        let n=as_int(v);let mut mag=if n<0{(-n) as u64}else{n as u64};let mut digits=[0u8;20];let mut start=20;
        loop{start-=1;digits[start]=b'0'+(mag%10) as u8;mag/=10;if mag==0{break;}}
        if n<0{debug_bytes(b"-",out,used)?;}return debug_bytes(&digits[start..],out,used);
    }
    // Standard mrubyedge 2.0.0 String#inspect wraps bytes in quotes without escaping.
    if is_str(v){debug_bytes(b"\"",out,used)?;debug_string(v,out,used)?;return debug_bytes(b"\"",out,used);}
    if let Some(h)=symbol_hash_value(v){
        let name=symbol_name_by_hash(ireps,ni,h,len).ok_or(ERR_BASE+272)?;
        let inspected=symbol_inspect(name,arena).ok_or(ERR_BASE+272)?;return debug_string(inspected,out,used);
    }
    if is_array(v){
        let i=as_array(v);if i>=MAX_ARRAYS{return Err(ERR_BASE+268);}
        if ancestors&(1u32<<i)!=0{return debug_bytes(b"[...]",out,used);}
        let o=arr_get(objs,i);debug_bytes(b"[",out,used)?;
        for k in 0..o.len as usize{if k!=0{debug_bytes(b", ",out,used)?;}debug_format(objects,classes,elem_get(elems,o.start as usize+k),out,used,ancestors|(1u32<<i),objs,elems,ireps,ni,len,arena)?;}
        return debug_bytes(b"]",out,used);
    }
    if is_user_object(v){
        let c=object_visible_class(objects[user_object_index(v)],classes);debug_bytes(b"#<",out,used)?;
        if c==NO_CLASS{debug_bytes(b"Object",out,used)?;}else{let name=symbol_name_by_hash(ireps,ni,classes[c as usize].hash,len).ok_or(ERR_BASE+272)?;debug_string(name,out,used)?;}
        debug_bytes(b":0x",out,used)?;let id=user_object_index(v)+1;let hex=b"0123456789abcdef";debug_bytes(&[hex[(id>>4)&15],hex[id&15],b'>'],out,used)?;return Ok(());
    }
    Err(ERR_BASE+268)
}
