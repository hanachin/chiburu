const STRING_BYTES:u32=1706151940;
const STRING_CHARS:u32=1571382826;
fn string_parts_method(h:u32)->bool{(cfg!(op_string_bytes)&&h==STRING_BYTES)||(cfg!(op_string_chars)&&h==STRING_CHARS)}
fn string_parts_dispatch(v:Value,h:u32,objs:&mut ArrayObjects,obj_count:&mut usize,elems:&mut ArrayValues,elem_used:&mut usize)->Result<Value,i64>{
    let n=str_len(v);let mut values=ArrayValues::new(V_NIL,ARRAY_ELEMS);let mut count=0;let mut pos=0;
    while pos<n{
        if count>=ARRAY_ELEMS{return Err(ERR_BASE+141);}
        if h==STRING_BYTES{values[count]=v_int(str_byte(v,pos) as i64);pos+=1;}else{let width=if string_binary(v){1}else{str_unit_width(v,pos)};values[count]=v_str(str_program(v),str_off(v)+pos,width);pos+=width;}count+=1;
    }
    array_from_values(&values[..count],objs,obj_count,elems,elem_used)
}
