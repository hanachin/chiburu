#[cfg(op_sprintf)]
struct FormatBuffer<'a>{bytes:&'a mut[u8],len:usize}
#[cfg(op_sprintf)]
impl core::fmt::Write for FormatBuffer<'_>{
    fn write_str(&mut self,s:&str)->core::fmt::Result{
        if s.len()>self.bytes.len()-self.len{return Err(core::fmt::Error);}self.bytes[self.len..self.len+s.len()].copy_from_slice(s.as_bytes());self.len+=s.len();Ok(())
    }
}
#[cfg(op_sprintf)]
fn sprintf_field(value:Value,kind:u8,width:i64,precision:i64,flags:i64,floats:&[f64;MAX_FLOATS],arena:&mut usize)->Result<Value,i64>{
    use core::fmt::Write;
    if width<0||width as u64>STRING_MAX as u64||precision>STRING_MAX as i64{return Err(ERR_BASE+269);}
    let mut body=ByteBuffer::new(0,STRING_MAX);let mut len=0;let mut prefix=[0u8;4];let mut prefix_len=0;let mut zero=flags&8!=0;let left=flags&1!=0;let plus=flags&2!=0;let space=flags&4!=0;let alternate=flags&16!=0;
    if matches!(kind,b's'|b'p'|b'c'){
        zero=false;
        if kind==b'c'&&is_int(value){let n=as_int(value);if !(0..=255).contains(&n){return Err(ERR_BASE+267);}body[0]=n as u8;len=1;}
        else{
            if !is_str(value){return Err(ERR_BASE+268);}let n=str_len(value);let take=if kind==b'c'{if n!=1{return Err(ERR_BASE+269);}1}else if precision<0{n}else{n.min(precision as usize)};
            if !body.reserve(take){return Err(ERR_BASE+272);}for i in 0..take{body[i]=str_byte(value,i);}len=take;
        }
    }else if matches!(kind,b'f'|b'F'|b'e'|b'E'|b'g'|b'G'){
        if !is_float(value){return Err(ERR_BASE+268);}let number=floats[float_index(value)];
        let negative=number.is_sign_negative()&&!number.is_nan();
        if negative||plus||space{prefix[0]=if negative{b'-'}else if plus{b'+'}else{b' '};prefix_len=1;}
        if !number.is_finite(){let text=if number.is_nan(){b"NaN"}else{b"Inf"};body[..3].copy_from_slice(text);len=3;zero=false;}
        else{
            let number=if negative{-number}else{number};let precision=if precision<0{6}else{precision as usize};let mut writer=FormatBuffer{bytes:&mut body[..precision.saturating_add(400)],len:0};
            match kind{b'f'|b'F'=>write!(writer,"{:.*}",precision,number),b'e'|b'E'=>write!(writer,"{:.*e}",precision,number),_=>return Err(ERR_BASE+269)}.map_err(|_|ERR_BASE+272)?;
            len=writer.len;
            if matches!(kind,b'e'|b'E'){
                if let Some(at)=body[..len].iter().position(|&c|c==b'e'){
                    let mut exponent=0i32;let mut negative=false;for &c in &body[at+1..len]{if c==b'-'{negative=true;}else if c.is_ascii_digit(){exponent=exponent*10+(c-b'0') as i32;}}
                    len=at;body[len]=kind;body[len+1]=if negative{b'-'}else{b'+'};len+=2;
                    if exponent>=100{body[len]=b'0'+(exponent/100) as u8;len+=1;}body[len]=b'0'+((exponent/10)%10) as u8;body[len+1]=b'0'+(exponent%10) as u8;len+=2;
                }
            }
            if alternate&&precision==0{
                let at=body[..len].iter().position(|&c|matches!(c,b'e'|b'E')).unwrap_or(len);if !body.reserve(len+1){return Err(ERR_BASE+272);}body.copy_within(at..len,at+1);body[at]=b'.';len+=1;
            }
        }
    }else{
        if !is_int(value){return Err(ERR_BASE+268);}let number=as_int(value);let base=match kind{b'b'|b'B'=>2,b'o'=>8,b'x'|b'X'=>16,b'd'|b'i'|b'u'=>10,_=>return Err(ERR_BASE+269)};
        let complemented=number<0&&base!=10&&!plus&&!space;
        let mut digits=[0u8;65];let mut count=0;let mut n=if complemented{(!number) as u64}else{number.unsigned_abs()};let chars=if kind==b'X'{b"0123456789ABCDEF"}else{b"0123456789abcdef"};
        loop{let mut d=(n%base) as usize;if complemented{d=base as usize-1-d;}digits[count]=chars[d];count+=1;n/=base;if n==0{break;}}
        if complemented{
            let fill=chars[base as usize-1];if digits[count-1]!=fill{digits[count]=fill;count+=1;}prefix[0]=b'.';prefix[1]=b'.';prefix_len=2;
        }else if number<0||plus||space{prefix[0]=if number<0{b'-'}else if plus{b'+'}else{b' '};prefix_len=1;}
        if alternate&&number!=0&&matches!(kind,b'x'|b'X'|b'b'|b'B'){prefix[prefix_len]=b'0';prefix[prefix_len+1]=kind;prefix_len+=2;}
        if precision==0&&number==0{count=0;}
        let min=if precision<0{0}else{precision as usize};let zeros=min.saturating_sub(count+if complemented{2}else{0});
        if !body.reserve(zeros+count){return Err(ERR_BASE+272);}if complemented{body[0]=digits[count-1];len=1;}
        for _ in 0..zeros{body[len]=b'0';len+=1;}
        for i in (0..count-if complemented{1}else{0}).rev(){body[len]=digits[i];len+=1;}
        if alternate&&kind==b'o'&&(len==0||body[0]!=b'0')&&!complemented{if !body.reserve(len+1){return Err(ERR_BASE+272);}body.copy_within(0..len,1);body[0]=b'0';len+=1;}
        if precision>=0{zero=false;}
    }
    let total=prefix_len+len;let pad=(width as usize).saturating_sub(total);if total+pad>STRING_MAX{return Err(ERR_BASE+272);}let mut output=ByteBuffer::new(0,STRING_MAX);let mut at=0;
    if !left&&!zero{for _ in 0..pad{output[at]=b' ';at+=1;}}
    output[at..at+prefix_len].copy_from_slice(&prefix[..prefix_len]);at+=prefix_len;
    let sign_digit=if !left&&zero&&prefix_len>=2&&prefix[0]==b'.'&&len>0{output[at]=body[0];at+=1;1}else{0};
    if !left&&zero{for _ in 0..pad{output[at]=b'0';at+=1;}}
    output[at..at+len-sign_digit].copy_from_slice(&body[sign_digit..len]);at+=len-sign_digit;
    if left{for _ in 0..pad{output[at]=b' ';at+=1;}}
    arena_put_bytes(output.as_ptr(),at,arena).ok_or(ERR_BASE+272)
}
