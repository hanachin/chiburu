fn array_strict_equal(a:Value,b:Value,objs:&ArrayObjects,elems:&ArrayValues,floats:&[f64;MAX_FLOATS],seen:&mut ArrayPairs)->bool{
    if a==b&&!is_float(a){return true;}
    if is_array(a)&&is_array(b){let x=as_array(a);let y=as_array(b);if seen[x].has(y){return false;}seen[x].insert(y);let x=arr_get(objs,x);let y=arr_get(objs,y);if x.len!=y.len{return false;}for i in 0..x.len as usize{if !array_strict_equal(elem_get(elems,x.start as usize+i),elem_get(elems,y.start as usize+i),objs,elems,floats,seen){return false;}}seen[as_array(a)].remove(as_array(b));return true;}
    if let Some(equal)=mixed_numeric_equal(a,b,true,floats){return equal;}value_eq(a,b)
}
fn array_compare_value(a:Value,b:Value,objs:&ArrayObjects,elems:&ArrayValues,floats:&[f64;MAX_FLOATS],seen:&mut ArrayPairs)->Option<i8>{
    if is_array(a)&&is_array(b){let x=as_array(a);let y=as_array(b);if seen[x].has(y){return Some(0);}seen[x].insert(y);let x=arr_get(objs,x);let y=arr_get(objs,y);for i in 0..x.len.min(y.len) as usize{let c=array_compare_value(elem_get(elems,x.start as usize+i),elem_get(elems,y.start as usize+i),objs,elems,floats,seen)?;if c!=0{return Some(c);}}return Some(if x.len<y.len{-1}else if x.len>y.len{1}else{0});}
    if value_eq(a,b){return Some(0);}range_cmp(a,b,floats)
}
fn array_compare_method(h:u32)->bool{(cfg!(op_array_eql)&&h==416126566)||(cfg!(op_array_cmp)&&h==218746724)}
fn array_compare_dispatch(v:Value,h:u32,args:&[Value],objs:&ArrayObjects,elems:&ArrayValues,floats:&[f64;MAX_FLOATS])->Result<Value,i64>{
    if args.len()!=1{return Err(ERR_BASE+28);}let mut seen=array_pairs(objs.len());
    Ok(if h==416126566{v_bool(array_strict_equal(v,args[0],objs,elems,floats,&mut seen))}else{array_compare_value(v,args[0],objs,elems,floats,&mut seen).map(|x|v_int(x as i64)).unwrap_or(V_NIL)})
}
