const STRING_APPEND:u32=2516001605;
const STRING_CLEAR:u32=1550717474;
const STRING_SETBYTE:u32=3803131457;
const STRING_SLICE_BANG:u32=1841348688;
const STRING_LSTRIP_BANG:u32=3188226438;
const STRING_RSTRIP_BANG:u32=775833184;
const STRING_STRIP_BANG:u32=1638416848;
fn string_mutate_method(h:u32)->bool{
    let h=canonical_string_method(h);
    (cfg!(op_string_append)&&h==STRING_APPEND)||
    (cfg!(op_string_clear)&&h==STRING_CLEAR)||
    (cfg!(op_string_setbyte)&&h==STRING_SETBYTE)||
    (cfg!(op_string_slice_bang)&&h==STRING_SLICE_BANG)||
    (cfg!(op_string_lstrip_bang)&&h==STRING_LSTRIP_BANG)||
    (cfg!(op_string_rstrip_bang)&&h==STRING_RSTRIP_BANG)||
    (cfg!(op_string_strip_bang)&&h==STRING_STRIP_BANG)
}
fn string_mutate_dispatch(v:Value,h:u32,argc:usize,arg:Value,arg2:Value,used:&mut usize)->Result<Value,i64>{
    let h=canonical_string_method(h);let n=str_len(v);
    #[cfg(op_string_clear)] if h==STRING_CLEAR{return string_replace(v,TAG_STR);}
    #[cfg(op_string_append)] if h==STRING_APPEND{
        let arg=if is_int(arg){let n=as_int(arg);let ch=if n>=0&&n<=0x10ffff{char::from_u32(n as u32)}else{None}.ok_or(ERR_BASE+287)?;
            let mut bytes=[0u8;4];arena_put_lit(ch.encode_utf8(&mut bytes).as_bytes(),used).ok_or(ERR_BASE+272)?
        }else{arg};
        if !is_str(arg){return Err(ERR_BASE+268);}
        let out=str_concat(v,arg,used).ok_or(ERR_BASE+272)?;return string_replace(v,out);
    }
    #[cfg(any(op_string_lstrip_bang,op_string_rstrip_bang,op_string_strip_bang))] if
        (cfg!(op_string_lstrip_bang)&&h==STRING_LSTRIP_BANG)||
        (cfg!(op_string_rstrip_bang)&&h==STRING_RSTRIP_BANG)||
        (cfg!(op_string_strip_bang)&&h==STRING_STRIP_BANG){
        let mut first=0;let mut last=n;
        while first<n&&matches!(str_byte(v,first),9..=13|32){first+=1;}
        while last>0&&matches!(str_byte(v,last-1),0|9..=13|32){last-=1;}
        let start=if h==STRING_RSTRIP_BANG{0}else{first};let end=if h==STRING_LSTRIP_BANG{n}else{last.max(start)};
        return if start==0&&end==n{Ok(V_NIL)}else{string_replace(v,v_str(str_program(v),str_off(v)+start,end-start))};
    }
    let mut buf=ByteBuffer::new(0,STRING_MAX);if !buf.reserve(n){return Err(ERR_BASE+272);}
    #[cfg(op_string_setbyte)] if h==STRING_SETBYTE{
        if !is_int(arg)||!is_int(arg2){return Err(ERR_BASE+268);}
        let mut index=as_int(arg);if index<0{index+=n as i64;}let value=as_int(arg2);
        if index<0||index>=n as i64||value<0||value>255{return Err(ERR_BASE+28);}
        for i in 0..n{buf[i]=str_byte(v,i);}buf[index as usize]=value as u8;
        let out=arena_put_lit(&buf[..n],used).ok_or(ERR_BASE+272)?;string_replace(v,out)?;return Ok(arg2);
    }
    #[cfg(op_string_slice_bang)] if h==STRING_SLICE_BANG{
        if !is_int(arg)||(argc==2&&!is_int(arg2)){return Err(ERR_BASE+268);}
        let mut chars=0;let mut pos=0;
        while pos<n{pos+=str_unit_width(v,pos);chars+=1;}
        let mut index=as_int(arg);if index<0{index+=chars as i64;}
        let count=if argc==1{1}else{as_int(arg2)};
        if index<0||index>chars as i64||(index==chars as i64&&argc==1)||count<0{return Ok(V_NIL);}
        let stop=index as usize+(count as u64).min((chars-index as usize) as u64) as usize;
        let mut pos=0;for _ in 0..index{pos+=str_unit_width(v,pos);}let start=pos;
        for _ in index as usize..stop{pos+=str_unit_width(v,pos);}let end=pos;
        let out=v_str(str_program(v),str_off(v)+start,end-start);
        for i in 0..start{buf[i]=str_byte(v,i);}for i in end..n{buf[start+i-end]=str_byte(v,i);}
        let rest=arena_put_lit(&buf[..n-(end-start)],used).ok_or(ERR_BASE+272)?;string_replace(v,rest)?;return Ok(out);
    }
    Err(ERR_BASE+26)
}
