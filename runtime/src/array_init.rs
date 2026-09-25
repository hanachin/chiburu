fn array_init_method(h:u32)->bool{(cfg!(op_array_initialize)&&h==3465713227)||(cfg!(op_array_initialize_copy)&&h==1234590049)}
fn array_init_dispatch(v:Value,h:u32,args:&[Value],floats:&[f64;MAX_FLOATS],objs:&mut ArrayObjects,elems:&mut ArrayValues,used:&mut usize)->Result<Value,i64>{
    let mut values=ArrayValues::new(V_NIL,ARRAY_ELEMS);
    if args.len()>2||(h==1234590049&&args.len()!=1){return Err(ERR_BASE+28);}
    let len=if args.is_empty(){0}else if is_array(args[0]){if args.len()!=1{return Err(ERR_BASE+28);}let src=arr_get(objs,as_array(args[0]));for i in 0..src.len as usize{values[i]=elem_get(elems,src.start as usize+i);}src.len as usize}else{
        if h==1234590049{return Err(ERR_BASE+268);}let k=value_integer(args[0],floats)?;if k<0{return Err(ERR_BASE+28);}if k>ARRAY_ELEMS as i64{return Err(ERR_BASE+141);}let x=if args.len()==2{args[1]}else{V_NIL};for i in 0..k as usize{values[i]=x;}k as usize};
    array_write_values(v,&values[..len],objs,elems,used)
}
