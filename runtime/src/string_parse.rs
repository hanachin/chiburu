const STRING_TO_F:u32=736859205;
fn string_parse_method(h:u32)->bool{h==STRING_TO_F}
fn string_parse_dispatch(v:Value,floats:&mut[f64;MAX_FLOATS],float_count:&mut usize)->Result<Value,i64>{
    let n=str_len(v);let mut buf=ByteBuffer::new(0,STRING_MAX);if !buf.reserve(n){return Err(ERR_BASE+272);}
    let mut i=0;while i<n&&matches!(str_byte(v,i),b' '|9|10|11|12|13){i+=1;}
    let mut size=0;if i<n&&matches!(str_byte(v,i),b'+'|b'-'){buf[size]=str_byte(v,i);size+=1;i+=1;}
    let mut digits=0;let mut dot=false;let mut last_digit=false;
    while i<n {let b=str_byte(v,i);
        if b.is_ascii_digit(){buf[size]=b;size+=1;digits+=1;last_digit=true;i+=1;}
        else if b==b'_'&&last_digit&&i+1<n&&str_byte(v,i+1).is_ascii_digit(){last_digit=false;i+=1;}
        else if b==b'.'&&!dot {buf[size]=b;size+=1;dot=true;last_digit=false;i+=1;}
        else {break;}
    }
    if digits>0&&i<n&&matches!(str_byte(v,i),b'e'|b'E'){
        let saved=size;buf[size]=b'e';size+=1;i+=1;
        if i<n&&matches!(str_byte(v,i),b'+'|b'-'){buf[size]=str_byte(v,i);size+=1;i+=1;}
        let mut exp_digits=0;last_digit=false;
        while i<n {let b=str_byte(v,i);if b.is_ascii_digit(){buf[size]=b;size+=1;exp_digits+=1;last_digit=true;i+=1;}
            else if b==b'_'&&last_digit&&i+1<n&&str_byte(v,i+1).is_ascii_digit(){last_digit=false;i+=1;}else{break;}}
        if exp_digits==0{size=saved;}
    }
    let f=if digits==0{0.0}else{core::str::from_utf8(&buf[..size]).unwrap_or("").parse::<f64>().unwrap_or(0.0)};
    if let Some(i)=(0..*float_count).find(|&i|floats[i].to_bits()==f.to_bits()){return Ok(v_float(i));}
    if *float_count>=MAX_FLOATS{return Err(ERR_BASE+254);}let i=*float_count;*float_count+=1;floats[i]=f;Ok(v_float(i))
}
