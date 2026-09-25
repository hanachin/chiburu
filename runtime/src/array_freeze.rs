static mut ARRAY_FROZEN:[bool;MAX_ARRAYS]=[false;MAX_ARRAYS];
fn array_frozen(v:Value)->bool{unsafe{core::ptr::addr_of!(ARRAY_FROZEN).cast::<bool>().add(as_array(v)).read()}}
fn array_mutator(h:u32)->bool{matches!(h,1459296072|3465713227|1234590049|1550717474|3410911226|1362321360|1409389383|2002081282|2272264157|2516001605|2642354096|4124019837|2704835779|2509913260|2163036624|1740784714|3438994214|1841348688|2326174264|2131452971)}
fn array_freeze_method(h:u32)->bool{(cfg!(op_array_freeze)&&h==818349986)||(cfg!(op_array_frozen)&&h==1644352244)}
fn array_freeze_dispatch(v:Value,h:u32,args:&[Value])->Result<Value,i64>{
    if !args.is_empty(){return Err(ERR_BASE+28);}
    if h==1644352244{return Ok(v_bool(array_frozen(v)));}
    if h==818349986{unsafe{core::ptr::addr_of_mut!(ARRAY_FROZEN).cast::<bool>().add(as_array(v)).write(true);}return Ok(v);}
    Err(ERR_BASE+39)
}
