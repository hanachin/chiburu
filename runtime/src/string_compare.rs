const STRING_EQL:u32=416126566;
const STRING_NE:u32=2428715011;
fn string_compare_method(h:u32)->bool{
    (cfg!(op_string_eql)&&h==STRING_EQL)||(cfg!(op_string_ne)&&h==STRING_NE)
}
fn string_compare_dispatch(v:Value,h:u32,arg:Value)->Value{
    let equal=is_str(arg)&&str_eq(v,arg);
    v_bool(if h==STRING_NE{!equal}else{equal})
}
