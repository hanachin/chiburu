// String handles retain identity while their immutable byte spans are replaced.
#[cfg(op_string_mut)] fn string_mutator(h:u32)->bool{matches!(h,1459296072|3590391575|2506809958|788918216|2552667661|2509913260|2704835779|3465713227|1234590049|2516001605|1550717474|3803131457|1841348688|3188226438|775833184|1638416848|1048896663|2771265088|309042655|52694236)}
const ACCESS_SET:u32=1459296072;
const ACCESS_BYTESLICE:u32=3982926751;
const ACCESS_BYTESPLICE:u32=3590391575;
const ACCESS_FREEZE:u32=818349986;
const ACCESS_FROZEN:u32=1644352244;
const ACCESS_INSPECT:u32=211395095;
fn string_access_method(h:u32)->bool{
    (cfg!(op_string_set)&&h==ACCESS_SET)||
    (cfg!(op_string_byteslice)&&h==ACCESS_BYTESLICE)||
    (cfg!(op_string_bytesplice)&&h==ACCESS_BYTESPLICE)||
    (cfg!(op_string_freeze)&&h==ACCESS_FREEZE)||
    (cfg!(op_string_frozen)&&h==ACCESS_FROZEN)||
    (cfg!(op_string_inspect)&&h==ACCESS_INSPECT)
}
// Returns a byte span. Read operations return nil for an out-of-range span;
// mutation operations convert that outcome to IndexError before changing bytes.
#[cfg(any(op_string_set,op_string_byteslice,op_string_bytesplice))]
fn string_span(
    v:Value,
    args:&[Value],
    bytes:bool,
    write:bool,
    #[cfg(op_range)] ranges:&[RangeObj;MAX_RANGES],
    #[cfg(op_float)] floats:&[f64;MAX_FLOATS],
)->Result<Option<(usize,usize)>,i64>{
    if args.is_empty()||args.len()>2{return Err(ERR_BASE+28);}
    let n=if bytes{str_len(v)}else{str_char_len(v)} as i64;
    let x=args[0];
    if !bytes&&args.len()==1&&is_str(x){let m=str_len(x);if m<=str_len(v){for i in 0..=str_len(v)-m{if (0..m).all(|j|str_byte(v,i+j)==str_byte(x,j)){return Ok(Some((i,m)));}}}return Ok(None);}
    let mut start;let count;
    #[cfg(op_range)]
    if is_range(x){
        if args.len()!=1{return Err(ERR_BASE+268);}
        let r=ranges[(native_id(x)-N_RANGE_BASE) as usize];(start,count)=range_slice_span(r,n,#[cfg(op_float)] floats)?;
    }else{
        start=value_integer(x,#[cfg(op_float)] floats)?;if start<0{start+=n;}
        count=if args.len()==2{value_integer(args[1],#[cfg(op_float)] floats)?}else{1};
        if !write&&args.len()==1&&start==n{return Ok(None);}
    }
    #[cfg(not(op_range))]
    {
        start=value_integer(x,#[cfg(op_float)] floats)?;if start<0{start+=n;}
        count=if args.len()==2{value_integer(args[1],#[cfg(op_float)] floats)?}else{1};
        if !write&&args.len()==1&&start==n{return Ok(None);}
    }
    if start<0||start>n||count<0{return Ok(None);}
    let end=start+count.min(n-start);
    let a=if bytes{start as usize}else{str_char_offset(v,start as usize)};
    let b=if bytes{end as usize}else{str_char_offset(v,end as usize)};Ok(Some((a,b-a)))
}
fn string_access(
    v:Value,
    h:u32,
    args:&[Value],
    #[cfg(op_range)] ranges:&[RangeObj;MAX_RANGES],
    #[cfg(op_float)] floats:&[f64;MAX_FLOATS],
    used:&mut usize,
)->Result<Value,i64>{
    #[cfg(any(op_string_freeze,op_string_frozen))] if
        (cfg!(op_string_freeze)&&h==ACCESS_FREEZE)||(cfg!(op_string_frozen)&&h==ACCESS_FROZEN){
        if !args.is_empty(){return Err(ERR_BASE+28);}
        #[cfg(op_string_frozen)] if h==ACCESS_FROZEN{return Ok(v_bool(string_frozen(v)));}
        #[cfg(op_string_freeze)] if h==ACCESS_FREEZE{
            if string_frozen(v){return Ok(v);}
            if v&STRING_HANDLE==0{return Err(ERR_BASE+268);}
            unsafe{(&mut *core::ptr::addr_of_mut!(STRING_FROZEN)).as_mut_ptr().add(((v>>3)&0x0fff_ffff) as usize).write(true);}return Ok(v);
        }
    }
    #[cfg(op_string_inspect)] if h==ACCESS_INSPECT{
        if !args.is_empty(){return Err(ERR_BASE+28);}
        return string_inspect_text(v,used);
    }
    #[cfg(op_string_byteslice)] if h==ACCESS_BYTESLICE {return Ok(match string_span(v,args,true,false,#[cfg(op_range)] ranges,#[cfg(op_float)] floats)?{Some((start,count))=>v_str(str_program(v),str_off(v)+start,count),None=>V_NIL});}
    #[cfg(any(op_string_set,op_string_bytesplice))] {
        if (cfg!(op_string_set)&&h==ACCESS_SET)||(cfg!(op_string_bytesplice)&&h==ACCESS_BYTESPLICE){
            if string_frozen(v){return Err(ERR_BASE+288);}
            let bytes=h==ACCESS_BYTESPLICE;
            if args.len()<2{return Err(ERR_BASE+28);}
            let span_args=if is_range(args[0]){1}else if bytes{2}else{args.len()-1};
            if span_args>=args.len()||(!bytes&&args.len()>3){return Err(ERR_BASE+28);}
            let replacement=args[span_args];if !is_str(replacement){return Err(ERR_BASE+268);}
            let (start,count)=string_span(v,&args[..span_args],bytes,true,#[cfg(op_range)] ranges,#[cfg(op_float)] floats)?.ok_or(ERR_BASE+286)?;
            let extra=&args[span_args+1..];
            let (rstart,rcount)=if extra.is_empty(){(0,str_len(replacement))}else{
                if !bytes{return Err(ERR_BASE+28);}string_span(replacement,extra,true,true,#[cfg(op_range)] ranges,#[cfg(op_float)] floats)?.ok_or(ERR_BASE+286)?
            };
            let n=str_len(v);let total=n-count+rcount;let mut buf=ByteBuffer::new(0,STRING_MAX);if !buf.reserve(total){return Err(ERR_BASE+272);}
            for i in 0..start{buf[i]=str_byte(v,i);}for i in 0..rcount{buf[start+i]=str_byte(replacement,rstart+i);}for i in start+count..n{buf[start+rcount+i-start-count]=str_byte(v,i);}
            let out=arena_put_lit(&buf[..total],used).ok_or(ERR_BASE+272)?;string_replace(v,out)?;return Ok(if bytes{v}else{replacement});
        }
    }
    Err(ERR_BASE+26)
}

#[cfg(any(op_string_inspect,op_array_join,op_array_text,op_hash_text,op_array_repeat,op_range_to_s,op_range_inspect))]
fn string_inspect_text(v:Value,used:&mut usize)->Result<Value,i64>{
        let mut buf=ByteBuffer::new(0,STRING_MAX);let mut size=1;buf[0]=b'"';let n=str_len(v);let mut i=0;
        while i<n{
            if !buf.reserve(size+6){return Err(ERR_BASE+272);}let b=str_byte(v,i);
            let escape=match b{10=>Some(b'n'),13=>Some(b'r'),9=>Some(b't'),11=>Some(b'v'),12=>Some(b'f'),8=>Some(b'b'),7=>Some(b'a'),27=>Some(b'e'),b'"'=>Some(b'"'),b'\\'=>Some(b'\\'),_=>None};
            if let Some(e)=escape{buf[size]=b'\\';buf[size+1]=e;size+=2;}
            else if b<32||b==127||(b>=128&&str_unit_width(v,i)==1){let hex=b"0123456789abcdef";buf[size]=b'\\';buf[size+1]=b'x';buf[size+2]=hex[(b>>4) as usize];buf[size+3]=hex[(b&15) as usize];size+=4;}
            else {if b==b'#'&&i+1<n&&matches!(str_byte(v,i+1),b'{'|b'$'|b'@'){buf[size]=b'\\';size+=1;}
                let width=if b>=128{str_unit_width(v,i)}else{1};if !buf.reserve(size+width+2){return Err(ERR_BASE+272);}for j in 0..width{buf[size]=str_byte(v,i+j);size+=1;}i+=width;continue;}
            i+=1;
        }
        buf[size]=b'"';size+=1;return arena_put_lit(&buf[..size],used).ok_or(ERR_BASE+272);
}
