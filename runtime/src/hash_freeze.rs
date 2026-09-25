static mut HASH_FROZEN:[bool;MAX_HASHES]=[false;MAX_HASHES];
fn hash_frozen(v:Value)->bool{unsafe{core::ptr::addr_of!(HASH_FROZEN).cast::<bool>().add(as_hash(v)).read()}}
fn hash_mutator(h:u32)->bool{let h=canonical_hash_method(h);matches!(h,3976445536|17212644|2568710565|2704835779|1409389383|2842797657|1740784714|1459296072|1550717474|4214242162)}
fn hash_freeze_method(h:u32)->bool{
    #[cfg(op_hash_freeze)] if h==818349986{return true;}
    #[cfg(op_hash_frozen)] if h==1644352244{return true;}
    false
}
fn hash_freeze_dispatch(v:Value,h:u32,argc:usize,kw:usize)->Result<Value,i64>{
    if argc!=0||kw!=0{return Err(ERR_BASE+28);}
    #[cfg(op_hash_freeze)] if h==818349986{unsafe{core::ptr::addr_of_mut!(HASH_FROZEN).cast::<bool>().add(as_hash(v)).write(true);}return Ok(v);}
    #[cfg(op_hash_frozen)] if h==1644352244{return Ok(v_bool(hash_frozen(v)));}
    Err(ERR_BASE+242)
}
