#[cfg(any(op_range_eq,op_range_eql))]
fn range_endpoint_equal(a:Value,b:Value,strict:bool,floats:&[f64;MAX_FLOATS])->bool{
    if let Some(equal)=mixed_numeric_equal(a,b,strict,floats){return equal;}
    value_eq(a,b)
}
#[cfg(any(op_range_eq,op_range_eql))]
fn range_equal(a:Value,b:Value,strict:bool,ranges:&[RangeObj;MAX_RANGES],floats:&[f64;MAX_FLOATS])->bool{
    if !is_range(b){return false;}if a==b{return true;}
    let a=ranges[(native_id(a)-N_RANGE_BASE) as usize];let b=ranges[(native_id(b)-N_RANGE_BASE) as usize];
    a.exclude==b.exclude&&range_endpoint_equal(a.begin,b.begin,strict,floats)&&range_endpoint_equal(a.end,b.end,strict,floats)
}
#[cfg(op_range_hash)]
fn range_endpoint_hash(v:Value,floats:&[f64;MAX_FLOATS])->u32{
    let mut h=2166136261u32;
    if is_str(v){return string_hash_value(v);}
    let n=hash_value_bits(v,floats);
    for b in n.to_le_bytes(){h=(h^b as u32).wrapping_mul(16777619);}h
}
#[cfg(op_range_hash)]
fn range_hash(r:RangeObj,floats:&[f64;MAX_FLOATS])->u32{
    let h=range_endpoint_hash(r.begin,floats).wrapping_mul(16777619)^range_endpoint_hash(r.end,floats);
    h.wrapping_mul(16777619)^if r.exclude{1}else{0}
}
#[cfg(any(op_range_to_s,op_range_inspect))]
fn range_endpoint_text(v:Value,inspect:bool,floats:&[f64;MAX_FLOATS],used:&mut usize)->Result<Value,i64>{
    if v==V_NIL{return arena_put_lit(b"",used).ok_or(ERR_BASE+272);}
    if is_str(v){return if inspect{string_inspect_text(v,used)}else{Ok(v)};}
    if is_int(v){return int_to_str(as_int(v),used).ok_or(ERR_BASE+272);}
    if is_float(v){return float_text(floats[float_index(v)],used);}
    Err(ERR_BASE+268)
}
#[cfg(any(op_range_to_s,op_range_inspect))]
fn range_text(r:RangeObj,inspect:bool,floats:&[f64;MAX_FLOATS],used:&mut usize)->Result<Value,i64>{
    let left=range_endpoint_text(r.begin,inspect,floats,used)?;
    let dots=arena_put_lit(if r.exclude{b"..."}else{b".."},used).ok_or(ERR_BASE+272)?;
    let right=range_endpoint_text(r.end,inspect,floats,used)?;
    let prefix=str_concat(left,dots,used).ok_or(ERR_BASE+272)?;
    str_concat(prefix,right,used).ok_or(ERR_BASE+272)
}
