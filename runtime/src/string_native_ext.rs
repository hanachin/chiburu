// Byte transforms follow mruby-string-ext; character traversal lives in Ruby.
const SX_0:u32=1981510002; // swapcase
const SX_1:u32=1077110185; // swapcase!
const SX_2:u32=2454262403; // casecmp
const SX_3:u32=967958004; // count
const SX_4:u32=1195724803; // tr
const SX_5:u32=1411196294; // tr!
const SX_6:u32=1601275621; // tr_s
const SX_7:u32=62334604; // tr_s!
const SX_8:u32=2790362983; // squeeze
const SX_9:u32=409242418; // squeeze!
const SX_10:u32=1740784714; // delete
const SX_11:u32=3251745905; // delete!
const SX_12:u32=488765235; // succ
const SX_13:u32=4000837974; // succ!
const SX_14:u32=1555467752; // next
const SX_15:u32=3160486763; // next!
const SX_16:u32=3663001223; // dump
const SX_17:u32=2720218798; // __vm_string_nextchar
const SX_18:u32=2411343850; // __vm_string_decimal
fn string_native_ext_method(h:u32)->bool{
    let h=canonical_string_method(h);
    (cfg!(op_string_swapcase)&&h==SX_0) ||
    (cfg!(op_string_swapcase_bang)&&h==SX_1) ||
    (cfg!(op_string_casecmp)&&h==SX_2) ||
    (cfg!(op_string_count_pattern)&&h==SX_3) ||
    (cfg!(op_string_tr)&&h==SX_4) ||
    (cfg!(op_string_tr_bang)&&h==SX_5) ||
    (cfg!(op_string_tr_s)&&h==SX_6) ||
    (cfg!(op_string_tr_s_bang)&&h==SX_7) ||
    (cfg!(op_string_squeeze)&&h==SX_8) ||
    (cfg!(op_string_squeeze_bang)&&h==SX_9) ||
    (cfg!(op_string_delete)&&h==SX_10) ||
    (cfg!(op_string_delete_bang)&&h==SX_11) ||
    (cfg!(op_string_succ)&&h==SX_12) ||
    (cfg!(op_string_succ_bang)&&h==SX_13) ||
    (cfg!(op_string_dump)&&h==SX_16) ||
    (cfg!(op_string_nextchar)&&h==SX_17) ||
    (cfg!(op_string_decimal)&&h==SX_18)
}

fn string_pattern(v:Value, values:&mut[u8;256])->Result<(usize,bool),i64>{
    if !is_str(v){return Err(ERR_BASE+268);}
    let n=str_len(v);let inverse=n>1&&str_byte(v,0)==b'^';let mut i=if inverse{1}else{0};let mut count=0;
    while i<n{
        let mut first=str_byte(v,i);i+=1;
        if first==b'\\'&&i<n{first=str_byte(v,i);i+=1;}
        if i+1<n&&str_byte(v,i)==b'-'{
            let last=str_byte(v,i+1);if first>last{return Err(ERR_BASE+28);}i+=2;
            for c in first..=last{if count==256{return Err(ERR_BASE+28);}values[count]=c;count+=1;}
        }else{if count==256{return Err(ERR_BASE+28);}values[count]=first;count+=1;}
    }
    Ok((count,inverse))
}
fn string_pattern_set(args:&[Value])->Result<[bool;256],i64>{
    let mut result=[true;256];
    for &arg in args{
        let mut values=[0u8;256];let (n,inverse)=string_pattern(arg,&mut values)?;
        let mut set=[inverse;256];for &c in &values[..n]{set[c as usize]=!inverse;}
        for i in 0..256{result[i]&=set[i];}
    }
    Ok(result)
}
fn string_native_ext(v:Value,h:u32,args:&[Value],used:&mut usize)->Result<Value,i64>{
    let h=canonical_string_method(h);let argc=args.len();let n=str_len(v);
    let bang=matches!(h,SX_1|SX_5|SX_7|SX_9|SX_11|SX_13|SX_15);
    let valid=match h{SX_2=>argc==1,SX_3|SX_10|SX_11=>argc>=1,SX_4|SX_5|SX_6|SX_7=>argc==2,SX_8|SX_9=>true,_=>argc==0};
    if !valid{return Err(ERR_BASE+28);}if bang&&string_frozen(v){return Err(ERR_BASE+288);}
    if cfg!(op_string_decimal)&&h==SX_18{return Ok(v_bool(n>0&&(0..n).all(|i|str_byte(v,i).is_ascii_digit())));}
    #[cfg(op_string_nextchar)] if h==SX_17{
        let (ch,_)=str_codepoint(v,0).ok_or(ERR_BASE+268)?;let next=char::from_u32(ch as u32+1).ok_or(ERR_BASE+287)?;
        let mut buf=[0u8;4];return arena_put_lit(next.encode_utf8(&mut buf).as_bytes(),used).ok_or(ERR_BASE+272);
    }
    if cfg!(op_string_casecmp)&&h==SX_2{
        if !is_str(args[0]){return Ok(V_NIL);}let other=args[0];let m=str_len(other);
        for i in 0..n.min(m){let a=str_byte(v,i).to_ascii_lowercase();let b=str_byte(other,i).to_ascii_lowercase();if a!=b{return Ok(v_int(if a<b{-1}else{1}));}}
        return Ok(v_int(if n<m{-1}else if n>m{1}else{0}));
    }
    let mut buf=ByteBuffer::new(0,STRING_MAX);let mut len=0;
    if (cfg!(op_string_swapcase)&&h==SX_0)||(cfg!(op_string_swapcase_bang)&&h==SX_1){
        if !buf.reserve(n){return Err(ERR_BASE+272);}for i in 0..n{let b=str_byte(v,i);buf[i]=if b.is_ascii_uppercase(){b.to_ascii_lowercase()}else{b.to_ascii_uppercase()};}len=n;
    }else if cfg!(op_string_dump)&&h==SX_16{
        buf[0]=b'"';len=1;
        for i in 0..n{
            let b=str_byte(v,i);if !buf.reserve(len+5){return Err(ERR_BASE+272);}
            let escaped=match b{10=>Some(b'n'),13=>Some(b'r'),9=>Some(b't'),11=>Some(b'v'),12=>Some(b'f'),8=>Some(b'b'),7=>Some(b'a'),27=>Some(b'e'),b'"'=>Some(b'"'),b'\\'=>Some(b'\\'),_=>None};
            if let Some(c)=escaped{buf[len]=b'\\';buf[len+1]=c;len+=2;}
            else if b<32||b>=127{buf[len]=b'\\';buf[len+1]=b'x';buf[len+2]=b"0123456789abcdef"[(b>>4) as usize];buf[len+3]=b"0123456789abcdef"[(b&15) as usize];len+=4;}
            else{buf[len]=b;len+=1;}
        }
        buf[len]=b'"';len+=1;
    }else if (cfg!(op_string_succ)&&h==SX_12)||(cfg!(op_string_succ_bang)&&h==SX_13){
        if !buf.reserve(n+1){return Err(ERR_BASE+272);}for i in 0..n{buf[i]=str_byte(v,i);}len=n;
        if n>0{
            let alnum=(0..n).any(|i|buf[i].is_ascii_alphanumeric());let mut carry=true;let mut insert=n;let mut prefix=1;
            for i in (0..n).rev(){
                let b=buf[i];if alnum&&!b.is_ascii_alphanumeric(){continue;}
                insert=i;
                if alnum{
                    if b==b'9'{buf[i]=b'0';prefix=b'1';}
                    else if b==b'z'{buf[i]=b'a';prefix=b'a';}
                    else if b==b'Z'{buf[i]=b'A';prefix=b'A';}
                    else{buf[i]=b+1;carry=false;break;}
                }else if b==255{buf[i]=0;}else{buf[i]=b+1;carry=false;break;}
            }
            if carry{for i in (insert..len).rev(){buf[i+1]=buf[i];}buf[insert]=prefix;len+=1;}
        }
    }else if (cfg!(op_string_tr)&&h==SX_4)||(cfg!(op_string_tr_bang)&&h==SX_5)||(cfg!(op_string_tr_s)&&h==SX_6)||(cfg!(op_string_tr_s_bang)&&h==SX_7){
        let mut from=[0u8;256];let (nf,inverse)=string_pattern(args[0],&mut from)?;
        let mut to=[0u8;256];let (nt,_)=string_pattern(args[1],&mut to)?;
        let mut map=[-1i16;256];
        if inverse{for i in 0..256{map[i]=if nt==0{-2}else{to[nt-1] as i16};}for &c in &from[..nf]{map[c as usize]=-1;}}
        else{for (i,&c) in from[..nf].iter().enumerate(){map[c as usize]=if nt==0{-2}else{to[i.min(nt-1)] as i16};}}
        let squeeze=matches!(h,SX_6|SX_7);let mut translated=false;
        for i in 0..n{
            let b=str_byte(v,i);let m=map[b as usize];if m==-2{continue;}
            let out=if m<0{b}else{m as u8};let changed=m>=0;
            if squeeze&&changed&&translated&&len>0&&buf[len-1]==out{continue;}
            if !buf.reserve(len+1){return Err(ERR_BASE+272);}buf[len]=out;len+=1;translated=changed;
        }
    }else if (cfg!(op_string_count_pattern)&&h==SX_3)||(cfg!(op_string_squeeze)&&h==SX_8)||(cfg!(op_string_squeeze_bang)&&h==SX_9)||(cfg!(op_string_delete)&&h==SX_10)||(cfg!(op_string_delete_bang)&&h==SX_11){
        let set=string_pattern_set(args)?;let mut total=0;
        for i in 0..n{
            let b=str_byte(v,i);let selected=set[b as usize];
            if h==SX_3{if selected{total+=1;}continue;}
            if matches!(h,SX_10|SX_11)&&selected{continue;}
            if matches!(h,SX_8|SX_9)&&selected&&len>0&&buf[len-1]==b{continue;}
            if !buf.reserve(len+1){return Err(ERR_BASE+272);}buf[len]=b;len+=1;
        }
        if h==SX_3{return Ok(v_int(total));}
    }else{return Err(ERR_BASE+28);}
    let changed=len!=n||(0..n).any(|i|buf[i]!=str_byte(v,i));
    if bang&&!changed&& !matches!(h,SX_13|SX_15){return Ok(V_NIL);}
    // Bang transforms update the existing handle without allocating another handle.
    if bang{
        if !arena_reserve(*used,len){return Err(ERR_BASE+272);}let start=*used;
        for i in 0..len{unsafe{*arena_ptr().add(start+i)=buf[i];}}*used+=len;
        let raw=(((start as u64)|((len as u64)<<16))<<3)|TAG_STR;
        return string_replace(v,raw);
    }
    arena_put_lit(&buf[..len],used).ok_or(ERR_BASE+272)
}
