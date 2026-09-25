// mruby binary directives. Native integers use the WebAssembly little-endian ABI.
fn pack_next(format:Value,pos:&mut usize)->Result<Option<(u8,usize,bool,bool)>,i64>{
    let len=str_len(format);
    while *pos<len{let c=str_byte(format,*pos);if c==b'#'{while *pos<len&&str_byte(format,*pos)!=b'\n'{*pos+=1;}}else if c.is_ascii_whitespace(){*pos+=1;}else{break;}}
    if *pos==len{return Ok(None);}let c=str_byte(format,*pos);*pos+=1;let mut big=matches!(c,b'n'|b'N'|b'g'|b'G');
    if *pos<len&&matches!(str_byte(format,*pos),b'<'|b'>'){big=str_byte(format,*pos)==b'>';*pos+=1;}
    let star=*pos<len&&str_byte(format,*pos)==b'*';if star{*pos+=1;return Ok(Some((c,0,true,big)));}
    let start=*pos;let mut n=0usize;
    while *pos<len&&str_byte(format,*pos).is_ascii_digit(){n=n.checked_mul(10).and_then(|n|n.checked_add((str_byte(format,*pos)-b'0') as usize)).ok_or(ERR_BASE+269)?;*pos+=1;}
    Ok(Some((c,if *pos==start{1}else{n},false,big)))
}
fn pack_width(c:u8)->Option<(usize,bool,bool)>{
    match c{b'C'=>Some((1,false,false)),b'c'=>Some((1,true,false)),b'S'|b'n'|b'v'=>Some((2,false,false)),b's'=>Some((2,true,false)),b'L'|b'I'|b'N'|b'V'=>Some((4,false,false)),b'l'|b'i'=>Some((4,true,false)),b'Q'=>Some((8,false,false)),b'q'=>Some((8,true,false)),b'f'|b'F'|b'e'|b'g'=>Some((4,false,true)),b'd'|b'D'|b'E'|b'G'=>Some((8,false,true)),_=>None}
}
fn pack_byte(out:&mut ByteBuffer,used:&mut usize,c:u8)->Result<(),i64>{if !out.reserve(*used+1){return Err(ERR_BASE+272);}out[*used]=c;*used+=1;Ok(())}
#[cfg(op_array_pack)]
fn pack_array(v:Value,format:Value,objs:&ArrayObjects,elems:&ArrayValues,floats:&[f64;MAX_FLOATS],arena:&mut usize)->Result<Value,i64>{
    let mut bytes=ByteBuffer::new(0,STRING_MAX);let mut used=0usize;let mut index=0;let mut pos=0;let o=arr_get(objs,as_array(v));
    while let Some((c,n,star,big))=pack_next(format,&mut pos)?{
        if matches!(c,b'x'|b'X'|b'@'){
            let target=if c==b'X'{used.checked_sub(n).ok_or(ERR_BASE+269)?}else if c==b'@'{n}else{used.checked_add(n).ok_or(ERR_BASE+269)?};
            if !bytes.reserve(target){return Err(ERR_BASE+272);}while used<target{pack_byte(&mut bytes,&mut used,0)?;}used=target;continue;
        }
        if let Some((width,_,float))=pack_width(c){
            let count=if star{o.len as usize-index}else{n.min(o.len as usize-index)};
            for _ in 0..count{
                if index>=o.len as usize{return Err(ERR_BASE+269);}let value=elem_get(elems,o.start as usize+index);index+=1;
                let bits=if float{let f=if is_int(value){as_int(value) as f64}else if is_float(value){floats[float_index(value)]}else{return Err(ERR_BASE+268);};if width==4{(f as f32).to_bits() as u64}else{f.to_bits()}}else{if !is_int(value){return Err(ERR_BASE+268);}as_int(value) as u64};
                for k in 0..width{pack_byte(&mut bytes,&mut used,(bits>>(8*if big{width-1-k}else{k})) as u8)?;}
            }
            continue;
        }
        if matches!(c,b'U'|b'w'){
            let count=if star{o.len as usize-index}else{n.min(o.len as usize-index)};
            for _ in 0..count{
                let value=elem_get(elems,o.start as usize+index);index+=1;if !is_int(value){return Err(ERR_BASE+268);}let value=as_int(value);
                if c==b'U'{
                    if value<0||value>0x10ffff{return Err(ERR_BASE+267);}let value=value as u32;
                    let width=if value<0x80{1}else if value<0x800{2}else if value<0x10000{3}else{4};
                    if width==1{pack_byte(&mut bytes,&mut used,value as u8)?;}else{let prefix=match width{2=>0xc0,3=>0xe0,_=>0xf0};pack_byte(&mut bytes,&mut used,prefix|((value>>(6*(width-1))) as u8))?;for k in (0..width-1).rev(){pack_byte(&mut bytes,&mut used,0x80|((value>>(6*k)) as u8&63))?;}}
                }else{
                    if value<0{return Err(ERR_BASE+269);}let mut value=value as u64;let mut group=[0u8;10];let mut size=0;
                    loop{group[size]=(value&127) as u8;size+=1;value>>=7;if value==0{break;}}
                    for k in (0..size).rev(){pack_byte(&mut bytes,&mut used,group[k]|if k!=0{128}else{0})?;}
                }
            }
            continue;
        }
        if matches!(c,b'm'|b'M'|b'u'){
            if index>=o.len as usize{continue;}let value=elem_get(elems,o.start as usize+index);index+=1;if !is_str(value){return Err(ERR_BASE+268);}
            pack_encode(c,value,n,star,&mut bytes,&mut used)?;continue;
        }
        if !matches!(c,b'a'|b'A'|b'Z'|b'b'|b'B'|b'h'|b'H'){return Err(ERR_BASE+269);}
        if index>=o.len as usize{continue;}let value=elem_get(elems,o.start as usize+index);index+=1;if !is_str(value){return Err(ERR_BASE+268);}let len=str_len(value);
        let count=if star{len+if c==b'Z'{1}else{0}}else{n};
        if matches!(c,b'a'|b'A'|b'Z'){
            for i in 0..count{let ch=if i<len{str_byte(value,i)}else if c==b'A'{b' '}else{0};pack_byte(&mut bytes,&mut used,ch)?;}
        }else{
            let bits=if matches!(c,b'b'|b'B'){1}else{4};let per=8/bits;let size=count.div_ceil(per);if !bytes.reserve(used+size){return Err(ERR_BASE+272);}
            for i in 0..size{bytes[used+i]=0;}
            for i in 0..count{let ch=if i<len{str_byte(value,i)}else{b'0'};let val=if bits==1{ch&1}else{match ch{b'0'..=b'9'=>ch-b'0',b'a'..=b'f'=>ch-b'a'+10,b'A'..=b'F'=>ch-b'A'+10,_=>ch&15}};let shift=if matches!(c,b'B'|b'H'){8-bits-(i%per)*bits}else{(i%per)*bits};bytes[used+i/per]|=val<<shift;}
            used+=size;
        }
    }
    arena_put_bytes(bytes.as_ptr(),used,arena).ok_or(ERR_BASE+272)
}
#[cfg(any(op_string_unpack,op_string_unpack1))]
fn unpack_string(v:Value,format:Value,first:bool,objs:&mut ArrayObjects,count:&mut usize,elems:&mut ArrayValues,used:&mut usize,floats:&mut[f64;MAX_FLOATS],float_count:&mut usize,arena:&mut usize)->Result<Value,i64>{
    let mut values=ArrayValues::new(V_NIL,ARRAY_ELEMS);let mut size=0;let mut offset=0usize;let mut pos=0;let len=str_len(v);
    macro_rules! emit{($v:expr)=>{{let value=$v;if first{return Ok(value);}if !values.reserve(size+1){return Err(ERR_BASE+141);}values[size]=value;size+=1;}};}
    while let Some((c,n,star,big))=pack_next(format,&mut pos)?{
        if matches!(c,b'x'|b'X'|b'@'){
            offset=if c==b'X'{offset.checked_sub(n).ok_or(ERR_BASE+269)?}else if c==b'@'{if star{len}else{n}}else if star{len}else{offset.checked_add(n).ok_or(ERR_BASE+269)?};if offset>len{return Err(ERR_BASE+269);}continue;
        }
        if let Some((width,signed,float))=pack_width(c){
            let repeat=if star{(len-offset)/width}else{n};
            for _ in 0..repeat{
                if offset==len{break;}
                if len-offset<width{emit!(V_NIL);continue;}
                let mut bits=0u64;for k in 0..width{bits|=(str_byte(v,offset+k) as u64)<<(8*if big{width-1-k}else{k});}offset+=width;
                let value=if float{
                    let f=if width==4{f32::from_bits(bits as u32) as f64}else{f64::from_bits(bits)};
                    let id=if let Some(i)=(0..*float_count).find(|&i|floats[i].to_bits()==f.to_bits()){i}else{if *float_count>=MAX_FLOATS{return Err(ERR_BASE+254);}let i=*float_count;floats[i]=f;*float_count+=1;i};v_float(id)
                }else{
                    let value=if signed{let shift=64-width*8;((bits<<shift) as i64)>>shift}else{if bits>INT_MAX_VALUE as u64{return Err(ERR_BASE+267);}bits as i64};if value<INT_MIN_VALUE||value>INT_MAX_VALUE{return Err(ERR_BASE+267);}v_int(value)
                };emit!(value);
            }
            continue;
        }
        if matches!(c,b'U'|b'w'){
            let repeat=if star{len-offset}else{n};
            for _ in 0..repeat{
                if offset==len{break;}let mut value=0u64;
                if c==b'U'{
                    let first=str_byte(v,offset);let width=match first{0..=127=>1,0xc2..=0xdf=>2,0xe0..=0xef=>3,0xf0..=0xf4=>4,_=>return Err(ERR_BASE+269)};
                    if width>len-offset{return Err(ERR_BASE+269);}value=(first&if width==1{127}else{(1<<(7-width))-1}) as u64;
                    for k in 1..width{let ch=str_byte(v,offset+k);if ch&0xc0!=0x80{return Err(ERR_BASE+269);}value=(value<<6)|(ch&63) as u64;}
                    let minimum=match width{1=>0,2=>0x80,3=>0x800,_=>0x10000};if value<minimum||value>0x10ffff{return Err(ERR_BASE+269);}offset+=width;
                }else{
                    loop{if offset==len{break;}let ch=str_byte(v,offset);offset+=1;if value>(INT_MAX_VALUE as u64-(ch&127) as u64)/128{return Err(ERR_BASE+267);}value=value*128+(ch&127) as u64;if ch&128==0{break;}if offset==len{break;}}
                }
                emit!(v_int(value as i64));
            }
            continue;
        }
        if matches!(c,b'm'|b'M'|b'u'){
            let mut text=ByteBuffer::new(0,STRING_MAX);let mut text_len=0;pack_decode(c,v,&mut offset,&mut text,&mut text_len)?;
            emit!(arena_put_bytes(text.as_ptr(),text_len,arena).ok_or(ERR_BASE+272)?);continue;
        }
        if !matches!(c,b'a'|b'A'|b'Z'|b'b'|b'B'|b'h'|b'H'){return Err(ERR_BASE+269);}
        let mut text=ByteBuffer::new(0,STRING_MAX);let mut text_len=0;
        if matches!(c,b'a'|b'A'|b'Z'){
            let take=if star{len-offset}else{n.min(len-offset)};let mut consumed=take;
            for i in 0..take{let ch=str_byte(v,offset+i);if c==b'Z'&&ch==0{if star{consumed=i+1;}break;}pack_byte(&mut text,&mut text_len,ch)?;}
            if c==b'A'{while text_len>0&&matches!(text[text_len-1],0|b' '){text_len-=1;}}
            offset+=consumed;
        }else{
            let bits=if matches!(c,b'b'|b'B'){1}else{4};let per=8/bits;let available=(len-offset)*per;let take=if star{available}else{n.min(available)};
            for i in 0..take{let shift=if matches!(c,b'B'|b'H'){8-bits-(i%per)*bits}else{(i%per)*bits};let digit=(str_byte(v,offset+i/per)>>shift)&((1<<bits)-1);pack_byte(&mut text,&mut text_len,b"0123456789abcdef"[digit as usize])?;}
            offset+=take.div_ceil(per);
        }
        emit!(arena_put_bytes(text.as_ptr(),text_len,arena).ok_or(ERR_BASE+272)?);
    }
    if first{Ok(V_NIL)}else{array_from_values(&values[..size],objs,count,elems,used)}
}

fn pack_hex(c:u8)->Option<u8>{match c{b'0'..=b'9'=>Some(c-b'0'),b'a'..=b'f'=>Some(c-b'a'+10),b'A'..=b'F'=>Some(c-b'A'+10),_=>None}}
fn pack_uu_char(c:u8)->u8{if c==0{b'`'}else{c+32}}
fn pack_base64_value(c:u8)->Option<u8>{match c{b'A'..=b'Z'=>Some(c-b'A'),b'a'..=b'z'=>Some(c-b'a'+26),b'0'..=b'9'=>Some(c-b'0'+52),b'+'=>Some(62),b'/'=>Some(63),_=>None}}
#[cfg(op_array_pack)]
fn pack_encode(c:u8,v:Value,n:usize,star:bool,out:&mut ByteBuffer,used:&mut usize)->Result<(),i64>{
    let len=str_len(v);let n=if star{1}else{n};
    if c==b'M'{
        let limit=if n<=1{72}else{n};let mut col=0;
        for i in 0..len{
            let ch=str_byte(v,i);
            if ch==b'\n'{pack_byte(out,used,ch)?;col=0;}
            else if ((32..=126).contains(&ch)&&ch!=b'=')||ch==b'\t'{
                if matches!(ch,b' '|b'\t')&&i+1<len&&str_byte(v,i+1)==b'\n'{for b in [b'=',b"0123456789ABCDEF"[(ch>>4) as usize],b"0123456789ABCDEF"[(ch&15) as usize]]{pack_byte(out,used,b)?;}col+=3;}
                else{pack_byte(out,used,ch)?;col+=1;}
            }else{for b in [b'=',b"0123456789ABCDEF"[(ch>>4) as usize],b"0123456789ABCDEF"[(ch&15) as usize]]{pack_byte(out,used,b)?;}col+=3;}
            if col>limit{pack_byte(out,used,b'=')?;pack_byte(out,used,b'\n')?;col=0;}
        }
        if col>0{pack_byte(out,used,b'=')?;pack_byte(out,used,b'\n')?;}return Ok(());
    }
    let line=if c==b'u'{if n<=1{45}else{n}}else if n==0{len.max(1)}else if n<3{45}else{n-n%3};
    let mut at=0;
    while at<len{
        let take=line.min(len-at);if c==b'u'{pack_byte(out,used,pack_uu_char((take&63) as u8))?;}
        let mut i=0;
        while i<take{
            let bytes=(take-i).min(3);let mut bits=0u32;for k in 0..bytes{bits|=(str_byte(v,at+i+k) as u32)<<(16-k*8);}
            for k in 0..4{let digit=((bits>>(18-k*6))&63) as u8;let ch=if c==b'u'{pack_uu_char(digit)}else if k>bytes{b'='}else{b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"[digit as usize]};pack_byte(out,used,ch)?;}
            i+=bytes;
        }
        if c==b'u'||n!=0{pack_byte(out,used,b'\n')?;}at+=take;
    }
    if c==b'u'&&len>0{pack_byte(out,used,b'`')?;pack_byte(out,used,b'\n')?;}Ok(())
}
#[cfg(any(op_string_unpack,op_string_unpack1))]
fn pack_decode(c:u8,v:Value,offset:&mut usize,out:&mut ByteBuffer,used:&mut usize)->Result<(),i64>{
    let len=str_len(v);
    if c==b'M'{
        while *offset<len{
            let ch=str_byte(v,*offset);*offset+=1;if ch!=b'='{pack_byte(out,used,ch)?;continue;}
            if *offset==len{break;}let a=str_byte(v,*offset);
            if a==b'\n'{*offset+=1;continue;}if a==b'\r'&&*offset+1<len&&str_byte(v,*offset+1)==b'\n'{*offset+=2;continue;}
            if *offset+1>=len{break;}let (Some(a),Some(b))=(pack_hex(a),pack_hex(str_byte(v,*offset+1)))else{break;};*offset+=2;pack_byte(out,used,(a<<4)|b)?;
        }
        *offset=len;return Ok(());
    }
    if c==b'm'{
        while len-*offset>=4{
            let mut group=[0u8;4];let mut padding=0;
            for i in 0..4{loop{if *offset==len{return Ok(());}let ch=str_byte(v,*offset);*offset+=1;if ch==b'='{padding+=1;break;}if let Some(x)=pack_base64_value(ch){group[i]=x;break;}}}
            let bits=((group[0] as u32)<<18)|((group[1] as u32)<<12)|((group[2] as u32)<<6)|group[3] as u32;
            let take=if padding==0{3}else if padding==1{2}else{1};for k in 0..take{pack_byte(out,used,(bits>>(16-k*8)) as u8)?;}if padding!=0{break;}
        }
        return Ok(());
    }
    while *offset<len{
        while *offset<len&&matches!(str_byte(v,*offset),b'\n'|b'\r'|b' '|b'\t'){*offset+=1;}
        if *offset==len{break;}let ch=str_byte(v,*offset);if !(32..=96).contains(&ch){break;}*offset+=1;let take=((ch-32)&63) as usize;if take==0{break;}let mut written=0;
        while written<take&&len-*offset>=4{
            let mut bits=0u32;
            for _ in 0..4{let ch=str_byte(v,*offset);if !(32..=96).contains(&ch){return Ok(());}*offset+=1;bits=(bits<<6)|((ch-32)&63) as u32;}
            let n=(take-written).min(3);for k in 0..n{pack_byte(out,used,(bits>>(16-k*8)) as u8)?;}written+=n;
        }
        while *offset<len&&str_byte(v,*offset)!=b'\n'{*offset+=1;}if *offset<len{*offset+=1;}
    }
    Ok(())
}
