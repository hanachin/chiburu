const STRING_INITIALIZE:u32=3465713227;
const STRING_INITIALIZE_COPY:u32=1234590049;
fn string_init_method(h:u32)->bool{
    (cfg!(op_string_initialize)&&h==STRING_INITIALIZE)||(cfg!(op_string_initialize_copy)&&h==STRING_INITIALIZE_COPY)
}
fn string_init_dispatch(v:Value,h:u32,args:&[Value])->Result<Value,i64>{
    if args.len()>1 || (h==STRING_INITIALIZE_COPY&&args.len()!=1){return Err(ERR_BASE+28);}
    let value=if args.is_empty(){TAG_STR}else{if !is_str(args[0]){return Err(ERR_BASE+268);}args[0]};
    string_replace(v,value)
}
