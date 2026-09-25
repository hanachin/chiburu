// Explicit traversal stack: nesting does not consume the native call stack.
fn collection_emit(bytes:&[u8],used:&mut usize)->Result<(),i64>{
    if !arena_reserve(*used,bytes.len()){return Err(ERR_BASE+272);}
    // Punctuation is part of the final String, not a separate Ruby object.
    for &byte in bytes{unsafe{*arena_ptr().add(*used)=byte;}*used+=1;}Ok(())
}
fn collection_string(v:Value,used:&mut usize)->Result<(),i64>{
    if !arena_reserve(*used,str_len(v)){return Err(ERR_BASE+272);}
    for i in 0..str_len(v){unsafe{*arena_ptr().add(*used)=str_byte(v,i);}*used+=1;}Ok(())
}
fn collection_text(root:Value,join:bool,sep:Value,ao:&ArrayObjects,av:&ArrayValues,ho:&HashObjects,hv:&HashValues,irs:&[Irep;MAX_IREPS],ni:usize,len:usize,#[cfg(op_float_text)] floats:&[f64;MAX_FLOATS],used:&mut usize)->Result<Value,i64>{
    if join&&sep!=V_NIL&&!is_str(sep){return Err(ERR_BASE+268);}
    let start=*used;
    let mut containers=[V_NIL;MAX_ARRAYS+MAX_HASHES];
    let mut positions=[0usize;MAX_ARRAYS+MAX_HASHES];
    let mut joins=[false;MAX_ARRAYS+MAX_HASHES];
    let mut depth=0usize;let mut arrays=ArrayBits::EMPTY;let mut hashes=HashBits::EMPTY;
    let mut pending=Some((root,join));
    loop{
        if let Some((v,joining))=pending.take(){
            #[cfg(op_float_text)] if is_float(v){float_text(floats[float_index(v)],used)?;continue;}
            if is_array(v)||is_hash(v){
                let array=is_array(v);let id=if array{as_array(v)}else{as_hash(v)};
                let seen=if array{arrays.has(id)}else{hashes.has(id)};
                if seen{
                    if joining&&array{return Err(ERR_BASE+28);}
                    collection_emit(if array{b"[...]"}else{b"{...}"},used)?;
                }else{
                    if depth==containers.len(){return Err(ERR_BASE+272);}
                    if array{arrays.insert(id);}else{hashes.insert(id);}
                    containers[depth]=v;positions[depth]=0;joins[depth]=joining&&array;depth+=1;
                    if !joining||!array{collection_emit(if array{b"["}else{b"{"},used)?;}
                }
            }else if v==V_NIL{if !joining{collection_emit(b"nil",used)?;}}
            else if v==V_TRUE{collection_emit(b"true",used)?;}
            else if v==V_FALSE{collection_emit(b"false",used)?;}
            else if is_str(v){if joining{collection_string(v,used)?;}else{string_inspect_text(v,used)?;}}
            else if is_int(v){int_to_str(as_int(v),used).ok_or(ERR_BASE+272)?;}
            else if let Some(hash)=symbol_hash_value(v){
                let name=symbol_name_by_hash(irs,ni,hash,len).ok_or(ERR_BASE+272)?;
                if joining{collection_string(name,used)?;}else{symbol_inspect(name,used).ok_or(ERR_BASE+272)?;}
            }else{return Err(ERR_BASE+272);}
        }
        loop{
            if depth==0{return Ok(v_str(false,start,*used-start));}
            let d=depth-1;let v=containers[d];let array=is_array(v);let id=if array{as_array(v)}else{as_hash(v)};
            let (offset,size)=if array{let o=arr_get(ao,id);(o.start as usize,o.len as usize)}else{let o=hash_get_obj(ho,id);(o.start as usize,o.len as usize*2)};
            let i=positions[d];
            if i==size{
                if array{arrays.remove(id);}else{hashes.remove(id);}
                if !joins[d]{collection_emit(if array{b"]"}else{b"}"},used)?;}
                depth-=1;continue;
            }
            positions[d]+=1;
            if array{
                if i!=0{if joins[d]{if sep!=V_NIL{collection_string(sep,used)?;}}else{collection_emit(b", ",used)?;}}
                pending=Some((elem_get(av,offset+i),joins[d]));break;
            }
            if i%2==0{
                if i!=0{collection_emit(b", ",used)?;}
                let key=hash_elem_get(hv,offset+i);
                if key!=V_TRUE{if let Some(hash)=symbol_hash_value(key){
                    collection_string(symbol_name_by_hash(irs,ni,hash,len).ok_or(ERR_BASE+272)?,used)?;
                    collection_emit(b": ",used)?;continue;
                }}
            }else{
                let key=hash_elem_get(hv,offset+i-1);
                if key==V_TRUE||symbol_hash_value(key).is_none(){collection_emit(b" => ",used)?;}
            }
            pending=Some((hash_elem_get(hv,offset+i),false));break;
        }
    }
}
