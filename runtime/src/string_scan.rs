const SS_INDEX:u32=151693739;
const SS_RINDEX:u32=2901030523;
const SS_HASH:u32=3469047761;
const SS_PIECE:u32=2457980467;
const SS_FIND:u32=3240260336;
const SS_WIDTH:u32=1336523909;
const SS_LINE:u32=1632290655;
const SS_MODE:u32=651039755;
const SS_EXPAND:u32=2752389659;
const SS_SUB:u32=3696113941;
const SS_SUB_BANG:u32=52694236;
const SS_GSUB:u32=469488164;
const SS_GSUB_BANG:u32=309042655;
fn string_scan_method(h:u32)->bool {
    (cfg!(op_string_hash)&&h==SS_HASH) ||
    (cfg!(op_string_scan_index)&&h==SS_INDEX) ||
    (cfg!(op_string_scan_rindex)&&h==SS_RINDEX) ||
    (cfg!(op_string_scan_piece)&&h==SS_PIECE) ||
    (cfg!(op_string_scan_find)&&h==SS_FIND) ||
    (cfg!(op_string_scan_width)&&h==SS_WIDTH) ||
    (cfg!(op_string_scan_line)&&h==SS_LINE) ||
    (cfg!(op_string_scan_mode)&&h==SS_MODE) ||
    (cfg!(op_string_scan_expand)&&h==SS_EXPAND)
}
fn string_scan_public_method(h:u32)->bool {
    (cfg!(op_string_scan_index)&&h==SS_INDEX) ||
    (cfg!(op_string_scan_rindex)&&h==SS_RINDEX) ||
    (cfg!(chiburu_core_31)&&h==1679098607) ||
    (cfg!(chiburu_core_32)&&h==2393342327) ||
    (cfg!(chiburu_core_33)&&matches!(h,SS_SUB|SS_SUB_BANG|SS_GSUB|SS_GSUB_BANG)) ||
    (cfg!(op_string_hash)&&h==SS_HASH)
}
fn scan_find(v:Value,pattern:Value,start:usize)->Option<usize>{
    let n=str_len(v);let m=str_len(pattern);
    if start>n||m>n-start{return None;}
    (start..=n-m).find(|&i|(0..m).all(|j|str_byte(v,i+j)==str_byte(pattern,j)))
}
fn scan_put(buf:&mut ByteBuffer,used:&mut usize,v:Value,start:usize,count:usize)->Result<(),i64>{
    if start>str_len(v)||count>str_len(v)-start||!buf.reserve(*used+count){return Err(ERR_BASE+272);}
    for i in 0..count{buf[*used+i]=str_byte(v,start+i);}*used+=count;Ok(())
}
fn string_scan(v:Value,h:u32,argc:usize,arg:Value,arg2:Value,arg3:Value,caller:u32,objs:&ArrayObjects,elems:&ArrayValues,used:&mut usize)->Result<Value,i64>{
    if (cfg!(op_string_scan_index)&&h==SS_INDEX)||(cfg!(op_string_scan_rindex)&&h==SS_RINDEX){
        if argc<1||argc>2{return Err(ERR_BASE+28);}if !is_str(arg)||(argc==2&&!is_int(arg2)){return Err(ERR_BASE+268);}
        let count=str_char_len(v) as i64;let mut offset=if argc==2{as_int(arg2)}else if h==SS_INDEX{0}else{count};
        if offset<0{offset+=count;}if offset<0||(h==SS_INDEX&&offset>count){return Ok(V_NIL);}offset=offset.min(count);
        let n=str_len(v);let m=str_len(arg);let mut pos=0;let mut index=0i64;let mut found=V_NIL;
        loop {
            if (if h==SS_INDEX{index>=offset}else{index<=offset}) && m<=n-pos && (0..m).all(|j|str_byte(v,pos+j)==str_byte(arg,j)){
                found=v_int(index);if h==SS_INDEX{return Ok(found);}
            }
            if pos==n||(h==SS_RINDEX&&index>=offset){break;}pos+=str_unit_width(v,pos);index+=1;
        }
        return Ok(found);
    }
    if !string_scan_method(h){return Err(ERR_BASE+26);}
    let expected=match h{SS_HASH|SS_MODE=>0,SS_WIDTH=>1,SS_EXPAND=>3,_=>2};
    if argc!=expected{return Err(ERR_BASE+28);}
    let n=str_len(v);
    if h==SS_HASH{return Ok(v_int(string_hash_value(v) as i64));}
    if h==SS_MODE{return Ok(v_int(match caller{SS_SUB=>0,SS_SUB_BANG=>1,SS_GSUB=>2,SS_GSUB_BANG=>3,_=>return Err(ERR_BASE+26)}));}
    if h==SS_FIND{
        if !is_str(arg)||!is_int(arg2)||as_int(arg2)<0{return Err(ERR_BASE+268);}
        return Ok(scan_find(v,arg,as_int(arg2) as usize).map(|p|v_int(p as i64)).unwrap_or(V_NIL));
    }
    if h==SS_EXPAND{
        if !is_str(arg)||!is_int(arg2)||!is_int(arg3)||as_int(arg2)<0||as_int(arg3)<0{return Err(ERR_BASE+268);}
        let start=as_int(arg2) as usize;let width=as_int(arg3) as usize;if start>n||width>n-start{return Err(ERR_BASE+268);}
        let mut buf=ByteBuffer::new(0,STRING_MAX);let mut size=0;let mut i=0;let m=str_len(arg);
        while i<m{
            if str_byte(arg,i)==b'\\'&&i+1<m{
                let b=str_byte(arg,i+1);
                match b{
                    b'\\'=>scan_put(&mut buf,&mut size,arg,i,1)?,
                    b'0'|b'&'=>scan_put(&mut buf,&mut size,v,start,width)?,
                    b'`'=>scan_put(&mut buf,&mut size,v,0,start)?,
                    b'\''=>scan_put(&mut buf,&mut size,v,start+width,n-start-width)?,
                    b'1'..=b'9'=>{},
                    _=>scan_put(&mut buf,&mut size,arg,i,2)?,
                }
                i+=2;
            }else{scan_put(&mut buf,&mut size,arg,i,1)?;i+=1;}
        }
        return arena_put_lit(&buf[..size],used).ok_or(ERR_BASE+272);
    }
    if !is_int(arg)||as_int(arg)<0{return Err(ERR_BASE+268);}let start=as_int(arg) as usize;if start>n{return Err(ERR_BASE+268);}
    if h==SS_PIECE{
        if !is_int(arg2)||as_int(arg2)<0||as_int(arg2) as usize>n-start{return Err(ERR_BASE+268);}
        return Ok(v_str(str_program(v),str_off(v)+start,as_int(arg2) as usize));
    }
    if h==SS_WIDTH{return Ok(v_int(if start==n{0}else if string_binary(v){1}else{str_unit_width(v,start)} as i64));}
    if h==SS_LINE{
        if !is_array(arg2){return Err(ERR_BASE+268);}let len=arr_get(objs,as_array(arg2)).len;
        if len==0{return Ok(v_int((start..n).find(|&i|str_byte(v,i)==10).map(|i|i+1).unwrap_or(n) as i64));}
        if len!=1{return Err(ERR_BASE+28);}let sep=array_index(arg2,0,objs,elems).unwrap_or(V_NIL);
        if sep==V_NIL{return Ok(v_int(n as i64));}if !is_str(sep){return Err(ERR_BASE+268);}
        let m=str_len(sep);
        if m==0{
            let mut end=n;let mut i=start;
            while i+1<n{if str_byte(v,i)==10&&str_byte(v,i+1)==10{end=i+2;while end<n&&str_byte(v,end)==10{end+=1;}break;}i+=1;}
            return Ok(v_int(end as i64));
        }
        return Ok(v_int(scan_find(v,sep,start).map(|i|i+m).unwrap_or(n) as i64));
    }
    Err(ERR_BASE+26)
}
