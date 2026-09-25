static mut HASH_DEFAULT_PROCS:[Value;MAX_HASHES]=[V_NIL;MAX_HASHES];
static mut HASH_DEFAULTS:[Value;MAX_HASHES]=[V_NIL;MAX_HASHES];
fn hash_default_method(h:u32)->bool{
    #[cfg(op_hash_default_value)] if h==4133493187{return true;}
    #[cfg(op_hash_default_proc_value)] if h==2911607670{return true;}
    #[cfg(op_hash_default_proc)] if h==2710365147{return true;}
    #[cfg(op_hash_default_set)] if h==2842797657{return true;}
    false
}
fn hash_default_dispatch(v:Value,h:u32,args:&[Value])->Result<Value,i64>{
    let id=as_hash(v);
    #[cfg(op_hash_default_value)] if h==4133493187{
        if !args.is_empty(){return Err(ERR_BASE+28);}
        return Ok(unsafe{core::ptr::addr_of!(HASH_DEFAULTS).cast::<Value>().add(id).read()});
    }
    #[cfg(op_hash_default_proc_value)] if h==2911607670{
        if !args.is_empty(){return Err(ERR_BASE+28);}
        return Ok(unsafe{core::ptr::addr_of!(HASH_DEFAULT_PROCS).cast::<Value>().add(id).read()});
    }
    #[cfg(op_hash_default_proc)] if h==2710365147{
        if !args.is_empty(){return Err(ERR_BASE+28);}
        return Ok(unsafe{core::ptr::addr_of!(HASH_DEFAULT_PROCS).cast::<Value>().add(id).read()});
    }
    #[cfg(op_hash_default_set)] if h==2842797657{
        if args.len()!=1{return Err(ERR_BASE+28);}
        unsafe{core::ptr::addr_of_mut!(HASH_DEFAULT_PROCS).cast::<Value>().add(id).write(V_NIL);core::ptr::addr_of_mut!(HASH_DEFAULTS).cast::<Value>().add(id).write(args[0]);}
        return Ok(args[0]);
    }
    Err(ERR_BASE+242)
}
fn hash_default_set_value(v:Value,value:Value){unsafe{core::ptr::addr_of_mut!(HASH_DEFAULTS).cast::<Value>().add(as_hash(v)).write(value);}}
fn hash_default_set_proc(v:Value,value:Value){unsafe{core::ptr::addr_of_mut!(HASH_DEFAULT_PROCS).cast::<Value>().add(as_hash(v)).write(value);}}
fn hash_default_copy(to:Value,from:Value){unsafe{
    let d=core::ptr::addr_of!(HASH_DEFAULTS).cast::<Value>().add(as_hash(from)).read();
    let p=core::ptr::addr_of!(HASH_DEFAULT_PROCS).cast::<Value>().add(as_hash(from)).read();
    core::ptr::addr_of_mut!(HASH_DEFAULTS).cast::<Value>().add(as_hash(to)).write(d);
    core::ptr::addr_of_mut!(HASH_DEFAULT_PROCS).cast::<Value>().add(as_hash(to)).write(p);
}}
