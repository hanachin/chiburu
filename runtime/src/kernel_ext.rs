#[cfg(any(op_kernel_parse_integer,op_kernel_parse_float))]
fn kernel_space(c:u8)->bool{matches!(c,9..=13|32)}
#[cfg(any(op_kernel_parse_integer,op_kernel_parse_float))]
fn kernel_digit(c:u8)->i64{match c{b'0'..=b'9'=>(c-b'0') as i64,b'a'..=b'z'=>(c-b'a'+10) as i64,b'A'..=b'Z'=>(c-b'A'+10) as i64,_=>-1}}
#[cfg(op_kernel_parse_integer)]
fn kernel_integer(v:Value,mut base:i64)->Result<Value,i64>{
    if base<0||base==1||base>36{return Err(ERR_BASE+269);}
    let n=str_len(v);let mut i=0;while i<n&&kernel_space(str_byte(v,i)){i+=1;}
    let neg=i<n&&str_byte(v,i)==b'-';if i<n&&matches!(str_byte(v,i),b'+'|b'-'){i+=1;}
    let prefix=if i+1<n&&str_byte(v,i)==b'0'{match str_byte(v,i+1){b'x'|b'X'=>16,b'o'|b'O'=>8,b'b'|b'B'=>2,b'd'|b'D'=>10,_=>0}}else{0};
    if base==0{base=if prefix!=0{prefix}else if i<n&&str_byte(v,i)==b'0'{8}else{10};}
    if base==prefix{i+=2;}
    let limit=if neg{1u64<<60}else{(1u64<<60)-1};let mut value=0u64;let mut any=false;
    while i<n{
        let c=str_byte(v,i);
        if c==b'_'{if !any||i+1>=n||kernel_digit(str_byte(v,i+1))<0||kernel_digit(str_byte(v,i+1))>=base{return Err(ERR_BASE+269);}i+=1;continue;}
        let d=kernel_digit(c);if d<0||d>=base{break;}
        if value>(limit-d as u64)/base as u64{return Err(ERR_BASE+267);}value=value*base as u64+d as u64;any=true;i+=1;
    }
    while i<n&&kernel_space(str_byte(v,i)){i+=1;}
    if !any||i!=n{return Err(ERR_BASE+269);}
    Ok(v_int(if neg{-(value as i64)}else{value as i64}))
}
#[cfg(op_kernel_parse_float)]
fn kernel_float(v:Value,floats:&mut[f64;MAX_FLOATS],count:&mut usize)->Result<Value,i64>{
    let mut start=0;let mut end=str_len(v);while start<end&&kernel_space(str_byte(v,start)){start+=1;}while end>start&&kernel_space(str_byte(v,end-1)){end-=1;}
    if start==end{return Err(ERR_BASE+269);}let sign_at=start+if matches!(str_byte(v,start),b'+'|b'-'){1}else{0};let hex_input=sign_at+2<end&&str_byte(v,sign_at)==b'0'&&matches!(str_byte(v,sign_at+1),b'x'|b'X');let mut buf=ByteBuffer::new(0,STRING_MAX);let mut size=0;
    for i in start..end{let c=str_byte(v,i);if c==b'_'{if i==start||i+1==end||!(if hex_input{str_byte(v,i-1).is_ascii_hexdigit()&&str_byte(v,i+1).is_ascii_hexdigit()}else{str_byte(v,i-1).is_ascii_digit()&&str_byte(v,i+1).is_ascii_digit()}){return Err(ERR_BASE+269);}}else{if !buf.reserve(size+1){return Err(ERR_BASE+272);}buf[size]=c;size+=1;}}
    let sign=if matches!(buf[0],b'+'|b'-'){1}else{0};if size==sign{return Err(ERR_BASE+269);}
    let value=if size>sign+2&&buf[sign]==b'0'&&matches!(buf[sign+1],b'x'|b'X'){
        if sign!=0{return Err(ERR_BASE+269);}let mut value=0.0;for &c in &buf[sign+2..size]{let d=kernel_digit(c);if d<0||d>=16{return Err(ERR_BASE+269);}value=value*16.0+d as f64;}if buf[0]==b'-'{-value}else{value}
    }else{
        if !buf[..size].iter().any(u8::is_ascii_digit)||buf[..size].iter().any(|c|!c.is_ascii_digit()&&!matches!(c,b'+'|b'-'|b'.'|b'e'|b'E')){return Err(ERR_BASE+269);}
        core::str::from_utf8(&buf[..size]).map_err(|_|ERR_BASE+269)?.parse::<f64>().map_err(|_|ERR_BASE+269)?
    };
    if let Some(i)=(0..*count).find(|&i|floats[i].to_bits()==value.to_bits()){return Ok(v_float(i));}if *count==MAX_FLOATS{return Err(ERR_BASE+254);}let i=*count;*count+=1;floats[i]=value;Ok(v_float(i))
}
