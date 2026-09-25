const STRING_INCLUDE:u32=333158536;
const STRING_END:u32=162540600;
const STRING_START:u32=697778949;
fn string_query_method(h:u32)->bool{
    (cfg!(op_string_start_with)&&h==STRING_START)||
    (cfg!(op_string_end_with)&&h==STRING_END)||
    (cfg!(op_string_include)&&h==STRING_INCLUDE)
}
fn string_query_dispatch(v:Value,h:u32,arg:Value)->Result<Value,i64>{
    if !is_str(arg){return Err(ERR_BASE+268);}
    let n=str_len(v);let m=str_len(arg);if m>n{return Ok(V_FALSE);}
    let first=if h==STRING_END{n-m}else{0};let last=if h==STRING_START{0}else{n-m};
    for offset in first..=last{if (0..m).all(|i|str_byte(v,offset+i)==str_byte(arg,i)){return Ok(V_TRUE);}}
    Ok(V_FALSE)
}
