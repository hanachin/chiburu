// RITE0400 LVAR contains symbol lengths followed by per-IREP local-name indices.
// Read on demand: no new VM capacity or persistent metadata table is needed.
#[cfg(op_proc_parameters)]
fn proc_lvar_section(base:usize,finish:usize)->Result<Option<(usize,usize,usize,usize)>,i64>{
    let mut p=base+20;
    while p+8<=finish {
        let size=be32(p+4) as usize;
        if size<8||size>finish-p{return Err(ERR_BASE+7);}
        if byte(p)==b'L'&&byte(p+1)==b'V'&&byte(p+2)==b'A'&&byte(p+3)==b'R'{
            let end=p+size;if p+12>end{return Err(ERR_BASE+7);}
            let count=be32(p+8) as usize;let symbols=p+12;let mut q=symbols;
            for _ in 0..count{if q+2>end{return Err(ERR_BASE+7);}let n=be16(q) as usize;q+=2;if n>end-q{return Err(ERR_BASE+7);}q+=n;}
            return Ok(Some((symbols,count,q,end)));
        }
        p+=size;
    }
    Ok(None)
}
#[cfg(op_proc_parameters)]
fn proc_lvar_records(base:usize,finish:usize,code:usize)->Result<Option<(usize,usize)>,i64>{
    let mut p=base+20;
    while p+8<=finish{
        let size=be32(p+4) as usize;if size<8||size>finish-p{return Err(ERR_BASE+7);}
        if byte(p)==b'I'&&byte(p+1)==b'R'&&byte(p+2)==b'E'&&byte(p+3)==b'P'{
            let end=p+size;let mut q=p+12;let mut preceding=0;
            while q+16<=end{
                let n=be32(q) as usize;if n<16||n>end-q{return Err(ERR_BASE+7);}let locals=be16(q+4) as usize;
                if locals==0{return Err(ERR_BASE+7);}if q+16==code{return Ok(Some((preceding,locals-1)));}
                preceding+=locals-1;q+=n;
            }
            return Ok(None);
        }
        p+=size;
    }
    Ok(None)
}
#[cfg(op_proc_parameters)]
fn proc_lvar_name(symbols:usize,count:usize,index:usize)->Option<Value>{
    if index>=count{return None;}
    let mut p=symbols;
    for i in 0..count{let n=be16(p) as usize;p+=2;if i==index{return Some(v_str(true,p,n));}p+=n;}
    None
}
#[cfg(op_proc_parameters)]
fn proc_name_hash(name:Value)->u32{string_hash_value(name)}
#[cfg(op_proc_parameters)]
fn proc_lvar_symbol(hash:u32,base:usize,finish:usize)->Option<Value>{
    let (symbols,count,_,_)=proc_lvar_section(base,finish).ok()??;let mut p=symbols;
    for _ in 0..count{let n=be16(p) as usize;p+=2;let mut h=2166136261u32;for i in 0..n{h=(h^byte(p+i) as u32).wrapping_mul(16777619);}if h==hash{return Some(v_str(true,p,n));}p+=n;}
    None
}
#[cfg(op_proc_parameters)]
fn proc_parameters(recv:Value,ir:Irep,ireps:&[Irep;MAX_IREPS],ni:usize,len:usize,arena_used:&mut usize,objs:&mut ArrayObjects,count:&mut usize,elems:&mut ArrayValues,used:&mut usize)->Result<Value,i64>{
    let code=ir.code as usize;
    let (base,finish)=if code<MAX_PROGRAM{(0,len)}else{
        #[cfg(op_iteration)]{(MAX_PROGRAM,MAX_PROGRAM+ITER_BYTES.len())}
        #[cfg(not(op_iteration))]{return array_from_values(&[],objs,count,elems,used);}
    };
    let table=proc_lvar_section(base,finish)?;
    if table.is_none()||ir.ilen<4||normalize_opcode(byte(code))!=52{return array_from_values(&[],objs,count,elems,used);}
    let (symbols,symbol_count,records,end)=table.unwrap();
    let (preceding,locals)=match proc_lvar_records(base,finish,code)?{Some(x)=>x,None=>return array_from_values(&[],objs,count,elems,used)};
    if preceding+locals>(end-records)/2{return Err(ERR_BASE+7);}
    let local_name=|i:usize|->Result<Option<Value>,i64>{
        if i>=locals{return Ok(None);}let index=be16(records+2*(preceding+i)) as usize;
        if index==0xffff{return Ok(None);}let name=proc_lvar_name(symbols,symbol_count,index).ok_or(ERR_BASE+7)?;Ok(Some(v_symbol(proc_name_hash(name))))
    };
    let raw=((byte(code+1) as u32)<<16)|((byte(code+2) as u32)<<8)|byte(code+3) as u32;
    let required=if closure_strict(recv){770990835}else{3173163386};
    let groups=[(required,(raw>>18)&31),(3173163386,(raw>>13)&31),(3938270615,(raw>>12)&1),(required,(raw>>7)&31),(3175700714,(raw>>1)&1),(3943480674,raw&1),(1746258028,(raw>>2)&31)];
    let mut values=[V_NIL;MAX_REGS];let mut size=0;let mut local=0;let mut keyrest=V_NIL;let mut block=V_NIL;
    for (kind,n) in groups{
        for _ in 0..n{
            if symbol_name_by_hash(ireps,ni,kind,len).is_none(){
                let text:&[u8]=match kind{770990835=>b"req",3173163386=>b"opt",3938270615=>b"rest",3175700714=>b"keyrest",3943480674=>b"block",_=>b"key"};
                let value=arena_put_lit(text,arena_used).ok_or(ERR_BASE+272)?;intern_value(value,ireps,ni,len)?;
            }
            let mut pair=[v_symbol(kind),V_NIL,V_NIL];let mut plen=1;
            if let Some(name)=local_name(local)?{pair[plen]=name;plen+=1;}
            if kind==3943480674{if let Some(name)=local_name(local+1)?{pair[plen]=name;plen+=1;}}
            let parameter=array_from_values(&pair[..plen],objs,count,elems,used)?;
            if kind==3175700714{keyrest=parameter;}else if kind==3943480674{block=parameter;}else{if size>=MAX_REGS{return Err(ERR_BASE+141);}values[size]=parameter;size+=1;}
            local+=1;
        }
        if kind==3943480674&&n==0{local+=1;}
    }
    for parameter in [keyrest,block]{if parameter!=V_NIL{if size>=MAX_REGS{return Err(ERR_BASE+141);}values[size]=parameter;size+=1;}}
    array_from_values(&values[..size],objs,count,elems,used)
}

// Append the names belonging to one IREP, omitting compiler-only rest/block slots.
#[cfg(op_lexical_reflect_state)]
fn lexical_local_names(ir:Irep,len:usize,values:&mut ArrayValues,used:&mut usize)->Result<(),i64>{
    let code=ir.code as usize;
    let (base,finish)=if code<MAX_PROGRAM{(0,len)}else{
        #[cfg(op_iteration)]{(MAX_PROGRAM,MAX_PROGRAM+ITER_BYTES.len())}
        #[cfg(not(op_iteration))]{return Ok(());}
    };
    let Some((symbols,count,records,end))=proc_lvar_section(base,finish)? else{return Ok(());};
    let Some((preceding,locals))=proc_lvar_records(base,finish,code)? else{return Ok(());};
    if preceding+locals>(end-records)/2{return Err(ERR_BASE+7);}
    for i in 0..locals{
        let index=be16(records+2*(preceding+i)) as usize;if index==0xffff{continue;}
        let name=proc_lvar_name(symbols,count,index).ok_or(ERR_BASE+7)?;
        if str_len(name)==0||matches!(str_byte(name,0),b'*'|b'&'){continue;}
        let value=v_symbol(proc_name_hash(name));if !values[..*used].contains(&value){if *used>=ARRAY_ELEMS{return Err(ERR_BASE+141);}values[*used]=value;*used+=1;}
    }
    Ok(())
}
