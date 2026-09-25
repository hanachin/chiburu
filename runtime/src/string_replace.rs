fn string_replace_method(h:u32)->bool{h==2704835779}
fn string_replace_dispatch(v:Value,arg:Value)->Result<Value,i64>{
    if !is_str(arg){return Err(ERR_BASE+268);}
    string_replace(v,arg)
}
