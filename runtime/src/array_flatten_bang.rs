fn array_flatten_bang_method(h:u32)->bool{h==H_ARY_FLATTEN_SELF}
fn array_flatten_bang_dispatch(v:Value,args:&[Value],objs:&mut ArrayObjects,elems:&mut ArrayValues,used:&mut usize)->Result<Value,i64>{
    if !args.is_empty(){return Err(ERR_BASE+28);}let mut ids=[0usize;MAX_ARRAYS];let mut positions=[0usize;MAX_ARRAYS];let mut depth=0usize;ids[0]=as_array(v);
    let mut values=ArrayValues::new(V_NIL,ARRAY_ELEMS);let mut n=0usize;let mut changed=false;let mut entry_n=[0usize;MAX_ARRAYS];let mut empty=ArrayBits::EMPTY;
    loop{let o=arr_get(objs,ids[depth]);if positions[depth]>=o.len as usize{if entry_n[depth]==n{empty.insert(ids[depth]);}if depth==0{break;}depth-=1;continue;}
        let x=elem_get(elems,o.start as usize+positions[depth]);positions[depth]+=1;if is_array(x){let id=as_array(x);changed=true;if empty.has(id){continue;}for j in 0..=depth{if ids[j]==id{return Err(ERR_BASE+277);}}if depth+1>=MAX_ARRAYS{return Err(ERR_BASE+277);}depth+=1;ids[depth]=id;positions[depth]=0;entry_n[depth]=n;}
        else{if n==ARRAY_ELEMS{return Err(ERR_BASE+141);}values[n]=x;n+=1;}}
    if !changed{return Ok(V_NIL);}array_write_values(v,&values[..n],objs,elems,used)
}
