const STRING_UPCASE:u32=3056763724;
const STRING_DOWNCASE:u32=3558484193;
const STRING_UPCASE_BANG:u32=1048896663;
const STRING_DOWNCASE_BANG:u32=2771265088;
fn string_case_method(h:u32)->bool{
    (cfg!(op_string_upcase)&&h==STRING_UPCASE)||
    (cfg!(op_string_downcase)&&h==STRING_DOWNCASE)||
    (cfg!(op_string_upcase_bang)&&h==STRING_UPCASE_BANG)||
    (cfg!(op_string_downcase_bang)&&h==STRING_DOWNCASE_BANG)
}
fn string_case_dispatch(v:Value,h:u32,used:&mut usize)->Result<Value,i64>{
    let n=str_len(v);let mut buf=ByteBuffer::new(0,STRING_MAX);if !buf.reserve(n){return Err(ERR_BASE+272);}
    let upper=h==STRING_UPCASE||h==STRING_UPCASE_BANG;
    for i in 0..n {let b=str_byte(v,i);buf[i]=if upper{b.to_ascii_uppercase()}else{b.to_ascii_lowercase()};}
    let bang=h==STRING_UPCASE_BANG||h==STRING_DOWNCASE_BANG;
    let same=(0..n).all(|i|buf[i]==str_byte(v,i));if bang&&same{return Ok(V_NIL);}
    let out=arena_put_lit(&buf[..n],used).ok_or(ERR_BASE+272)?;
    if bang{string_replace(v,out)}else{Ok(out)}
}
