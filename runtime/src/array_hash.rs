fn array_hash_value(v:Value,objs:&ArrayObjects,elems:&ArrayValues,floats:&[f64;MAX_FLOATS],seen:ArrayBits,depth:usize)->u32{
    if depth>MAX_ARRAYS{return 0x9e3779b9;}
    if is_array(v){let id=as_array(v);if seen.has(id){return 0x9e3779b9;}let mut seen=seen;seen.insert(id);let o=arr_get(objs,id);let mut h=2166136261u32;for i in 0..o.len as usize{h=(h^array_hash_value(elem_get(elems,o.start as usize+i),objs,elems,floats,seen,depth+1)).wrapping_mul(16777619);}return h;}
    if is_str(v){return string_hash_value(v);}
    let raw=hash_value_bits(v,floats);(raw as u32)^((raw>>32) as u32)
}
fn array_hash_dispatch(v:Value,args:&[Value],objs:&ArrayObjects,elems:&ArrayValues,floats:&[f64;MAX_FLOATS])->Result<Value,i64>{
    if !args.is_empty(){return Err(ERR_BASE+28);}Ok(v_int(array_hash_value(v,objs,elems,floats,ArrayBits::EMPTY,0) as i64))
}
