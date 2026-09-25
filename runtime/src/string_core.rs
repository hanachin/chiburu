const STRING_CAPITALIZE:u32=4026674147;
const STRING_CAPITALIZE_BANG:u32=2506809958;
const STRING_CHOP:u32=2452180537;
const STRING_CHOP_BANG:u32=788918216;
const STRING_CHOMP:u32=1648961022;
const STRING_CHOMP_BANG:u32=2552667661;
const STRING_REVERSE:u32=558918661;
const STRING_REVERSE_BANG:u32=2509913260;

fn string_core_method(h:u32)->bool{
    (cfg!(op_string_capitalize)&&h==STRING_CAPITALIZE)||
    (cfg!(op_string_capitalize_bang)&&h==STRING_CAPITALIZE_BANG)||
    (cfg!(op_string_chop)&&h==STRING_CHOP)||
    (cfg!(op_string_chop_bang)&&h==STRING_CHOP_BANG)||
    (cfg!(op_string_chomp)&&h==STRING_CHOMP)||
    (cfg!(op_string_chomp_bang)&&h==STRING_CHOMP_BANG)||
    (cfg!(op_string_reverse)&&h==STRING_REVERSE)||
    (cfg!(op_string_reverse_bang)&&h==STRING_REVERSE_BANG)
}

fn string_core_dispatch(v:Value,h:u32,argc:usize,arg:Value,used:&mut usize)->Result<Value,i64>{
    let optional=(cfg!(op_string_chomp)&&h==STRING_CHOMP)||(cfg!(op_string_chomp_bang)&&h==STRING_CHOMP_BANG);
    if argc>if optional{1}else{0}{return Err(ERR_BASE+28);}
    let n=str_len(v);
    let bang=(cfg!(op_string_capitalize_bang)&&h==STRING_CAPITALIZE_BANG)||
        (cfg!(op_string_chop_bang)&&h==STRING_CHOP_BANG)||
        (cfg!(op_string_chomp_bang)&&h==STRING_CHOMP_BANG)||
        (cfg!(op_string_reverse_bang)&&h==STRING_REVERSE_BANG);
    let chop=(cfg!(op_string_chop)&&h==STRING_CHOP)||(cfg!(op_string_chop_bang)&&h==STRING_CHOP_BANG);
    let chomp=(cfg!(op_string_chomp)&&h==STRING_CHOMP)||(cfg!(op_string_chomp_bang)&&h==STRING_CHOMP_BANG);
    if chop||chomp{
        let mut end=n;
        if chop{
            if n>1&&str_byte(v,n-2)==13&&str_byte(v,n-1)==10{end=n-2;}
            else if n>0{let mut pos=0;while pos<n{end=pos;pos+=str_unit_width(v,pos);}}
        }else{
            if argc==1&&!is_str(arg){return Err(ERR_BASE+268);}
            if argc==0||str_eq_lit(arg,b"\n"){
                if end>0&&str_byte(v,end-1)==10{end-=1;if end>0&&str_byte(v,end-1)==13{end-=1;}}
                else if end>0&&str_byte(v,end-1)==13{end-=1;}
            }else if str_len(arg)==0{
                while end>0&&str_byte(v,end-1)==10{end-=1;if end>0&&str_byte(v,end-1)==13{end-=1;}}
            }else{
                let m=str_len(arg);if m<=n&&(0..m).all(|i|str_byte(v,n-m+i)==str_byte(arg,i)){end=n-m;}
            }
        }
        if bang&&end==n{return Ok(V_NIL);}
        let value=v_str(str_program(v),str_off(v),end);
        return if bang{string_replace(v,value)}else{Ok(value)};
    }
    let mut buf=ByteBuffer::new(0,STRING_MAX);if !buf.reserve(n){return Err(ERR_BASE+272);}
    let reverse=(cfg!(op_string_reverse)&&h==STRING_REVERSE)||(cfg!(op_string_reverse_bang)&&h==STRING_REVERSE_BANG);
    if reverse{
        let mut pos=0;while pos<n{let width=str_unit_width(v,pos);let target=n-pos-width;for i in 0..width{buf[target+i]=str_byte(v,pos+i);}pos+=width;}
    }else{
        for i in 0..n{let b=str_byte(v,i);buf[i]=if i==0{b.to_ascii_uppercase()}else{b.to_ascii_lowercase()};}
        if bang&&(0..n).all(|i|buf[i]==str_byte(v,i)){return Ok(V_NIL);}
    }
    let value=arena_put_lit(&buf[..n],used).ok_or(ERR_BASE+272)?;
    if bang{string_replace(v,value)}else{Ok(value)}
}
