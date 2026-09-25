fn array_index_method(h:u32)->bool{let h=canonical_array_method(h);(cfg!(op_array_get)&&h==1947613349)||(cfg!(op_array_set)&&h==1459296072)}
fn array_index_integer(v:Value,#[cfg(op_array_index_float)] floats:&[f64;MAX_FLOATS])->Result<i64,i64>{
    if is_int(v){return Ok(as_int(v));}
    #[cfg(op_array_index_float)] if is_float(v){let f=floats[float_index(v)];if !f.is_finite()||f<INT_MIN_VALUE as f64||f>=((INT_MAX_VALUE as f64)+1.0){return Err(ERR_BASE+287);}return Ok(f as i64);}
    Err(ERR_BASE+268)
}
#[cfg(op_array_index_range)]
fn array_index_range_span(r:RangeObj,n:i64,#[cfg(op_array_index_float)] floats:&[f64;MAX_FLOATS])->Result<(i64,i64),i64>{
    let mut start=if r.begin==V_NIL{0}else{array_index_integer(r.begin,#[cfg(op_array_index_float)] floats)?};if start<0{start+=n;}
    let mut end=if r.end==V_NIL{n}else{array_index_integer(r.end,#[cfg(op_array_index_float)] floats)?};
    if r.end!=V_NIL{if end<0{end+=n;}if !r.exclude{end=end.saturating_add(1);}}
    Ok((start,end.saturating_sub(start).max(0)))
}
fn array_index_dispatch(v:Value,h:u32,args:&[Value],#[cfg(op_array_index_range)] ranges:&[RangeObj;MAX_RANGES],#[cfg(op_array_index_float)] floats:&[f64;MAX_FLOATS],objs:&mut ArrayObjects,count:&mut usize,elems:&mut ArrayValues,used:&mut usize)->Result<Value,i64>{
    let h=canonical_array_method(h);let o=arr_get(objs,as_array(v));let n=o.len as usize;let write=h==1459296072;let arity=args.len();
    if arity<if write{2}else{1}||arity>if write{3}else{2}{return Err(ERR_BASE+28);}
    let spans=arity-if write{1}else{0};let x=args[0];let mut start;let length;
    #[cfg(op_array_index_range)]
    if is_range(x){if spans!=1{return Err(ERR_BASE+268);}let r=ranges[(native_id(x)-N_RANGE_BASE) as usize];(start,length)=array_index_range_span(r,n as i64,#[cfg(op_array_index_float)] floats)?;}
    else{start=array_index_integer(x,#[cfg(op_array_index_float)] floats)?;if start<0{start+=n as i64;}length=if spans==2{array_index_integer(args[1],#[cfg(op_array_index_float)] floats)?}else{1};}
    #[cfg(not(op_array_index_range))]
    {start=array_index_integer(x,#[cfg(op_array_index_float)] floats)?;if start<0{start+=n as i64;}length=if spans==2{array_index_integer(args[1],#[cfg(op_array_index_float)] floats)?}else{1};}
    let mut values=ArrayValues::new(V_NIL,ARRAY_ELEMS);
    if !write{
        if start<0||start>n as i64||length<0{return Ok(V_NIL);}if spans==1&&{#[cfg(op_array_index_range)]{!is_range(x)}#[cfg(not(op_array_index_range))]{true}}{return Ok(if start==n as i64{V_NIL}else{elem_get(elems,o.start as usize+start as usize)});}
        let k=length.min(n as i64-start) as usize;for i in 0..k{values[i]=elem_get(elems,o.start as usize+start as usize+i);}return array_from_values(&values[..k],objs,count,elems,used);
    }
    if start<0||length<0{return Err(ERR_BASE+286);}if start>=ARRAY_ELEMS as i64{return Err(ERR_BASE+141);}let start=start as usize;let removed=length.min(n.saturating_sub(start) as i64) as usize;let replacement=args[arity-1];let splice=spans==2||{#[cfg(op_array_index_range)]{is_range(x)}#[cfg(not(op_array_index_range))]{false}};
    let rlen=if splice&&is_array(replacement){arr_get(objs,as_array(replacement)).len as usize}else{1};let total=n.max(start)-removed+rlen;if total>ARRAY_ELEMS{return Err(ERR_BASE+141);}
    for i in 0..start.min(n){values[i]=elem_get(elems,o.start as usize+i);}for i in 0..rlen{values[start+i]=if splice&&is_array(replacement){let r=arr_get(objs,as_array(replacement));elem_get(elems,r.start as usize+i)}else{replacement};}
    for i in start+removed..n{values[start+rlen+i-start-removed]=elem_get(elems,o.start as usize+i);}
    array_write_values(v,&values[..total],objs,elems,used)?;Ok(replacement)
}
