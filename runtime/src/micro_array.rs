// Experimental storage primitives. Algorithm/loop control lives in micro-array-write.rb.
// The VM calls this only from the registered body's local primitive map.
#[cfg(op_micro_probe)] static mut MICRO_CALLS:u32=0;
#[cfg(op_micro_probe)] #[unsafe(no_mangle)] pub extern "C" fn micro_calls()->u32{unsafe{MICRO_CALLS}}
fn micro_array_primitive(id:usize,args:&[Value;3],objs:&mut ArrayObjects,count:usize,elems:&mut ArrayValues,used:&mut usize,floats:&[f64;MAX_FLOATS],float_count:usize)->Result<Value,i64>{
    #[cfg(op_micro_probe)] unsafe{MICRO_CALLS+=1;}
    let integer=|v:Value|if is_int(v){Ok(as_int(v))}else{Err(ERR_BASE+262)};
    match id {
        MICRO_FAIL_FROZEN=>return Err(ERR_BASE+288),
        MICRO_INDEX_INTEGER=>{let v=args[0];if is_float(v)&&float_index(v)>=float_count{return Err(ERR_BASE+262);}return value_integer(v,floats).map(v_int);},
        MICRO_INDEX_LT=>return Ok(v_bool(integer(args[0])?<integer(args[1])?)),
        MICRO_INDEX_ADD=>{let n=integer(args[0])?.checked_add(integer(args[1])?).ok_or(ERR_BASE+267)?;return if (INT_MIN_VALUE..=INT_MAX_VALUE).contains(&n){Ok(v_int(n))}else{Err(ERR_BASE+267)};},
        MICRO_FAIL_INDEX=>return Err(ERR_BASE+286),
        MICRO_ARRAY_LIMIT=>return Ok(v_int(ARRAY_ELEMS as i64)),
        MICRO_FAIL_CAPACITY=>return Err(ERR_BASE+141),
        MICRO_ARRAY_FROZEN|MICRO_ARRAY_LEN|MICRO_ARRAY_RESERVE_EXACT|MICRO_ARRAY_WRITE_CAP|MICRO_ARRAY_COMMIT_LEN=>{},
        _=>return Err(ERR_BASE+262),
    }
    let v=args[0];if !is_array(v)||as_array(v)>=count||as_array(v)>=MAX_ARRAYS{return Err(ERR_BASE+262);}
    let index=as_array(v);let mut o=arr_get(objs,index);
    if o.len>o.cap||o.start as usize+o.cap as usize>*used||*used>ARRAY_ELEMS{return Err(ERR_BASE+262);}
    if id==MICRO_ARRAY_FROZEN{return Ok(v_bool(array_frozen(v)));}
    if id==MICRO_ARRAY_LEN{return Ok(v_int(o.len as i64));}
    // Defense in depth for every mutating storage operation.
    if array_frozen(v){return Err(ERR_BASE+288);}
    let n=integer(args[1])?;if n<0||n>ARRAY_ELEMS as i64{return Err(ERR_BASE+262);}let n=n as usize;
    match id {
        MICRO_ARRAY_RESERVE_EXACT=>{
            if n<o.len as usize{return Err(ERR_BASE+262);}
            if n>o.cap as usize {
                if !elems.reserve(*used+n){return Err(ERR_BASE+141);}
                // All failure checks precede mutation; source/destination do not overlap.
                for i in 0..o.len as usize{elem_set(elems,*used+i,elem_get(elems,o.start as usize+i));}
                o.start=*used as u32;o.cap=n as u32;*used+=n;arr_set(objs,index,o);
            }
        },
        MICRO_ARRAY_WRITE_CAP=>{if n>=o.cap as usize{return Err(ERR_BASE+262);}elem_set(elems,o.start as usize+n,args[2]);},
        MICRO_ARRAY_COMMIT_LEN=>{if n>o.cap as usize||n<o.len as usize{return Err(ERR_BASE+262);}o.len=n as u32;arr_set(objs,index,o);},
        _=>return Err(ERR_BASE+262),
    }
    Ok(V_NIL)
}
// Instrumented builds only. Verifies storage boundaries without exposing primitives
// to Ruby. Not linked into the measured B artifact.
#[cfg(op_micro_probe)] #[unsafe(no_mangle)]
pub extern "C" fn micro_storage_checks()->u32{
    let mut objs=[ArrayObj{start:0,len:0,cap:0};MAX_ARRAYS];
    let mut elems=ArrayValues::new(v_int(7),ARRAY_ELEMS);let mut floats=[0.0;MAX_FLOATS];
    let v=v_array(0);objs[0]=ArrayObj{start:0,len:1,cap:1};
    let mut used=ARRAY_ELEMS-1;let mut bits=0;
    if micro_array_primitive(MICRO_ARRAY_RESERVE_EXACT,&[v,v_int(2),V_NIL],&mut objs,1,&mut elems,&mut used,&floats,0)==Err(ERR_BASE+141)&&used==ARRAY_ELEMS-1&&objs[0].start==0&&objs[0].len==1&&objs[0].cap==1&&elems.iter().all(|x|*x==v_int(7)){bits|=1;}
    used=1;
    if micro_array_primitive(MICRO_ARRAY_RESERVE_EXACT,&[v,v_int(3),V_NIL],&mut objs,1,&mut elems,&mut used,&floats,0)==Ok(V_NIL)&&used==4&&objs[0].start==1&&objs[0].len==1&&objs[0].cap==3&&elems[1]==v_int(7){bits|=2;}
    if micro_array_primitive(MICRO_ARRAY_RESERVE_EXACT,&[v,v_int(2),V_NIL],&mut objs,1,&mut elems,&mut used,&floats,0)==Ok(V_NIL)&&used==4{bits|=4;}
    if micro_array_primitive(MICRO_ARRAY_WRITE_CAP,&[v,v_int(3),V_NIL],&mut objs,1,&mut elems,&mut used,&floats,0)==Err(ERR_BASE+262){bits|=8;}
    if micro_array_primitive(MICRO_ARRAY_COMMIT_LEN,&[v,v_int(4),V_NIL],&mut objs,1,&mut elems,&mut used,&floats,0)==Err(ERR_BASE+262)&&objs[0].len==1{bits|=16;}
    if micro_array_primitive(MICRO_ARRAY_LEN,&[v_array(1),V_NIL,V_NIL],&mut objs,1,&mut elems,&mut used,&floats,0)==Err(ERR_BASE+262){bits|=32;}
    if micro_array_primitive(MICRO_INDEX_ADD,&[v_int(INT_MAX_VALUE),v_int(1),V_NIL],&mut objs,1,&mut elems,&mut used,&floats,0)==Err(ERR_BASE+267){bits|=64;}
    if micro_array_primitive(MICRO_INDEX_INTEGER,&[v_float(0),V_NIL,V_NIL],&mut objs,1,&mut elems,&mut used,&floats,0)==Err(ERR_BASE+262){bits|=128;}
    floats[0]=f64::INFINITY;
    if micro_array_primitive(MICRO_INDEX_INTEGER,&[v_float(0),V_NIL,V_NIL],&mut objs,1,&mut elems,&mut used,&floats,1)==Err(ERR_BASE+287){bits|=256;}
    floats[0]=f64::NAN;
    if micro_array_primitive(MICRO_INDEX_INTEGER,&[v_float(0),V_NIL,V_NIL],&mut objs,1,&mut elems,&mut used,&floats,1)==Err(ERR_BASE+287){bits|=512;}
    bits
}
