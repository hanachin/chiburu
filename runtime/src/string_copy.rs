const STRING_B:u32=3876335077;
const STRING_DUP:u32=3543200294;
fn string_copy_method(h:u32)->bool{(cfg!(op_string_b)&&h==STRING_B)||(cfg!(op_string_dup)&&h==STRING_DUP)}
fn string_copy_dispatch(v:Value,h:u32)->Value{
    let out=v_str(str_program(v),str_off(v),str_len(v));string_set_binary(out,h==STRING_B)
}
