fn array_write_values(v:Value,values:&[Value],objs:&mut ArrayObjects,elems:&mut ArrayValues,used:&mut usize)->Result<Value,i64>{
    let id=as_array(v);let mut o=arr_get(objs,id);if values.len()>o.cap as usize{if !elems.reserve(*used+values.len()){return Err(ERR_BASE+141);}o.start=*used as u32;o.cap=values.len() as u32;*used+=values.len();}
    for (i,x) in values.iter().enumerate(){elem_set(elems,o.start as usize+i,*x);}o.len=values.len() as u32;arr_set(objs,id,o);Ok(v)
}
fn array_copy_range(v:Value,start:usize,count:usize,objs:&mut ArrayObjects,obj_count:&mut usize,elems:&mut ArrayValues,used:&mut usize)->Result<Value,i64>{
    let o=arr_get(objs,as_array(v));let mut values=ArrayValues::new(V_NIL,ARRAY_ELEMS);
    for i in 0..count{values[i]=elem_get(elems,o.start as usize+start+i);}array_from_values(&values[..count],objs,obj_count,elems,used)
}
fn array_remove_at(v:Value,index:i64,objs:&mut ArrayObjects,elems:&mut ArrayValues)->Value{
    let id=as_array(v);let mut o=arr_get(objs,id);let n=o.len as usize;let mut i=index;if i<0{i+=n as i64;}if i<0||i>=n as i64{return V_NIL;}let i=i as usize;let result=elem_get(elems,o.start as usize+i);
    for j in i+1..n{let x=elem_get(elems,o.start as usize+j);elem_set(elems,o.start as usize+j-1,x);}elem_set(elems,o.start as usize+n-1,V_NIL);o.len-=1;arr_set(objs,id,o);result
}
fn array_remove_prefix(v:Value,count:usize,objs:&mut ArrayObjects,elems:&mut ArrayValues){
    let id=as_array(v);let mut o=arr_get(objs,id);let n=o.len as usize;let count=count.min(n);
    for i in count..n{let x=elem_get(elems,o.start as usize+i);elem_set(elems,o.start as usize+i-count,x);}for i in n-count..n{elem_set(elems,o.start as usize+i,V_NIL);}o.len=(n-count) as u32;arr_set(objs,id,o);
}
fn array_split_method(h:u32)->bool{
    let mut found=false;
    #[cfg(any(op_array_get,op_array_set))] {found=found||array_index_method(h);}
    #[cfg(any(op_array_initialize,op_array_initialize_copy))] {found=found||array_init_method(h);}
    #[cfg(any(op_array_eql,op_array_cmp))] {found=found||array_compare_method(h);}
    #[cfg(op_array_hash)] {found=found||h==3469047761;}
    #[cfg(any(op_array_freeze,op_array_frozen))] {found=found||array_freeze_method(h);}
    found
}
fn array_api_method(h:u32)->bool{
    let mut found=false;
    #[cfg(op_array_at)] {found=found||array_at_method(h);}
    #[cfg(op_array_clear)] {found=found||array_clear_method(h);}
    #[cfg(op_array_delete_at)] {found=found||array_delete_at_method(h);}
    #[cfg(any(op_array_first,op_array_last))] {found=found||array_edge_method(h);}
    #[cfg(any(op_array_pop,op_array_shift))] {found=found||array_pop_shift_method(h);}
    #[cfg(op_array_unshift)] {found=found||array_unshift_method(h);}
    found
}
fn array_value_method(h:u32)->bool{
    let mut found=false;
    #[cfg(op_array_copy)] {found=found||array_copy_method(h);}
    #[cfg(op_array_query)] {found=found||array_query_method(h);}
    #[cfg(op_array_flatten_bang)] {found=found||array_flatten_bang_method(h);}
    #[cfg(op_array_equal)] {found=found||array_equal_method(h);}
    #[cfg(op_array_concat)] {found=found||array_concat_method(h);}
    found
}
fn array_extra_method(h:u32)->bool{array_api_method(h)||array_value_method(h)}
