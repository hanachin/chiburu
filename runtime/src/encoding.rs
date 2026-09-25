// Binary is a per-string interpretation flag, not a transcoding operation.
// Bit 62 is outside the offset/length fields (bits 3..58).
const STRING_BINARY:Value=1<<62;
fn string_binary(v:Value)->bool{string_raw(v)&STRING_BINARY!=0}
fn string_set_binary(v:Value,binary:bool)->Value{
    let raw=(string_raw(v)&!STRING_BINARY)|if binary{STRING_BINARY}else{0};
    #[cfg(op_string_mut)] if v&STRING_HANDLE!=0{unsafe{(&mut *core::ptr::addr_of_mut!(STRING_OBJECTS)).as_mut_ptr().add(((v>>3)&0x0fff_ffff) as usize).write(raw);}return v;}
    raw
}
#[cfg(op_encoding_query)] const ENCODING_HASH:u32=3204174320;
#[cfg(op_encoding_force)] const FORCE_ENCODING_HASH:u32=1842847452;
#[cfg(op_encoding_valid)] const VALID_ENCODING_HASH:u32=681926540;
#[cfg(op_encoding_query)] fn encoding_query(v:Value,argc:usize,kw:usize,enc:[Value;2])->Result<Value,i64>{
    if argc!=0||kw!=0{return Err(ERR_BASE+28);}Ok(enc[if string_binary(v){1}else{0}])
}
#[cfg(op_encoding_valid)] fn encoding_valid(v:Value,argc:usize,kw:usize)->Result<Value,i64>{
    if argc!=0||kw!=0{return Err(ERR_BASE+28);}
    if string_binary(v){return Ok(V_TRUE);}
    let mut p=0;while p<str_len(v){let n=str_unit_width(v,p);if n==1&&str_byte(v,p)&0x80!=0{return Ok(V_FALSE);}p+=n;}Ok(V_TRUE)
}
#[cfg(op_encoding_force)] fn encoding_force(v:Value,argc:usize,kw:usize,arg:Value)->Result<Value,i64>{
    if argc!=1||kw!=0{return Err(ERR_BASE+28);}
    if !is_str(arg){return Err(ERR_BASE+268);}
    let mut bytes=[0u8;10];let n=str_len(arg);if n>bytes.len(){return Err(ERR_BASE+28);}
    for i in 0..n{bytes[i]=str_byte(arg,i).to_ascii_lowercase();}
    let binary=match &bytes[..n]{b"utf-8"=>false,b"ascii-8bit"|b"binary"=>true,_=>return Err(ERR_BASE+28)};
    Ok(string_set_binary(v,binary))
}
