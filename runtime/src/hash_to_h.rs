fn hash_to_h_method(h:u32)->bool{h==H_HASH_TO_H}
fn hash_to_h_dispatch(v:Value,args:&[Value])->Result<Value,i64>{if !args.is_empty(){return Err(ERR_BASE+28);}Ok(v)}
