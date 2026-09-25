// mruby-numeric-ext operations. Public entry points are feature-gated per method.
const NX_0:u32=3848448840; // div
const NX_1:u32=3710465492; // zero?
const NX_2:u32=618564339; // nonzero?
const NX_3:u32=1479764693; // pow
const NX_4:u32=1745961985; // gcd
const NX_5:u32=1432093007; // lcm
const NX_6:u32=2037154611; // ceildiv
const NX_7:u32=3341842954; // even?
const NX_8:u32=498581427; // odd?
const NX_9:u32=3467475007; // digits
const NX_10:u32=2112764879; // sqrt
const NX_11:u32=3310431389; // bit_length

fn numeric_ext_supports(recv:Value,h:u32)->bool{
    (cfg!(op_numeric_div)&&(is_int(recv)||is_float(recv))&&h==NX_0)||
    (cfg!(op_integer_zero)&&is_int(recv)&&h==NX_1)||
    (cfg!(op_float_zero)&&is_float(recv)&&h==NX_1)||
    (cfg!(op_integer_nonzero)&&is_int(recv)&&h==NX_2)||
    (cfg!(op_float_nonzero)&&is_float(recv)&&h==NX_2)||
    (cfg!(op_numeric_pow)&&is_int(recv)&&h==NX_3)||
    (cfg!(op_numeric_gcd)&&is_int(recv)&&h==NX_4)||
    (cfg!(op_numeric_lcm)&&is_int(recv)&&h==NX_5)||
    (cfg!(op_numeric_ceildiv)&&is_int(recv)&&h==NX_6)||
    (cfg!(op_numeric_even)&&is_int(recv)&&h==NX_7)||
    (cfg!(op_numeric_odd)&&is_int(recv)&&h==NX_8)||
    (cfg!(op_numeric_digits)&&is_int(recv)&&h==NX_9)||
    (cfg!(op_numeric_sqrt)&&recv==v_native(N_REFLECT_BASE)&&h==NX_10)||
    (cfg!(op_numeric_bit_length)&&is_int(recv)&&h==NX_11)
}

fn numeric_ext(recv:Value,h:u32,args:&[Value],floats:&mut[f64;MAX_FLOATS],fc:&mut usize,objs:&mut ArrayObjects,oc:&mut usize,elems:&mut ArrayValues,used:&mut usize)->Result<Value,i64>{
    let argc=args.len();
    let n=if is_int(recv){as_int(recv)}else{0};
    #[cfg(op_integer_zero)] if h==NX_1&&is_int(recv){
        if argc!=0{return Err(ERR_BASE+28);}return Ok(v_bool(n==0));
    }
    #[cfg(op_float_zero)] if h==NX_1&&is_float(recv){
        if argc!=0{return Err(ERR_BASE+28);}return Ok(v_bool(floats[float_index(recv)]==0.0));
    }
    #[cfg(op_integer_nonzero)] if h==NX_2&&is_int(recv){
        if argc!=0{return Err(ERR_BASE+28);}return Ok(if n==0{V_NIL}else{recv});
    }
    #[cfg(op_float_nonzero)] if h==NX_2&&is_float(recv){
        if argc!=0{return Err(ERR_BASE+28);}return Ok(if floats[float_index(recv)]==0.0{V_NIL}else{recv});
    }
    #[cfg(op_numeric_even)] if h==NX_7{if argc!=0{return Err(ERR_BASE+28);}return Ok(v_bool((n&1)==0));}
    #[cfg(op_numeric_odd)] if h==NX_8{if argc!=0{return Err(ERR_BASE+28);}return Ok(v_bool((n&1)==1));}
    #[cfg(op_numeric_bit_length)] if h==NX_11{if argc!=0{return Err(ERR_BASE+28);}let bits=if n<0{!n}else{n} as u64;return Ok(v_int((64-bits.leading_zeros()) as i64));}
    #[cfg(op_numeric_digits)] if h==NX_9{
        if argc>1{return Err(ERR_BASE+28);}let base=if argc==0{10}else{if !is_int(args[0]){return Err(ERR_BASE+268);}as_int(args[0])};
        if n<0||base<2{return Err(ERR_BASE+28);}let mut values=[V_NIL;64];let mut count=0;let mut value=n;
        loop{values[count]=v_int(value%base);count+=1;value/=base;if value==0{break;}}
        return array_from_values(&values[..count],objs,oc,elems,used);
    }
    #[cfg(any(op_numeric_div,op_numeric_ceildiv))] if
        (cfg!(op_numeric_div)&&h==NX_0)||(cfg!(op_numeric_ceildiv)&&h==NX_6){
        if argc!=1{return Err(ERR_BASE+28);}let arg=args[0];if !is_int(arg)&&!is_float(arg){return Err(ERR_BASE+268);}
        if is_int(recv)&&is_int(arg){let d=as_int(arg);let (floor_q,r)=integer_floor_divmod(n,d)?;let q=if h==NX_0{floor_q}else{floor_q+if r==0{0}else{1}};if q<INT_MIN_VALUE||q>INT_MAX_VALUE{return Err(ERR_BASE+267);}return Ok(v_int(q));}
        let a=if is_int(recv){n as f64}else{floats[float_index(recv)]};let b=if is_int(arg){as_int(arg) as f64}else{floats[float_index(arg)]};
        if b==0.0{return Err(ERR_BASE+31);}let q=if h==NX_0{libm::floor(a/b)}else{libm::ceil(a/b)};if !q.is_finite(){return Err(ERR_BASE+290);}if q<INT_MIN_VALUE as f64||q>=-(INT_MIN_VALUE as f64){return Err(ERR_BASE+267);}return Ok(v_int(q as i64));
    }
    #[cfg(op_numeric_sqrt)] if h==NX_10{
        if argc!=1||!is_int(args[0]){return Err(if argc!=1{ERR_BASE+28}else{ERR_BASE+268});}let other=as_int(args[0]);if other<0{return Err(ERR_BASE+28);}let n=other as u64;let mut lo=0u64;let mut hi=(1u64<<31).min(n+1);
        while lo+1<hi{let mid=lo+(hi-lo)/2;if mid<=n/mid{lo=mid;}else{hi=mid;}}return Ok(v_int(lo as i64));
    }
    #[cfg(any(op_numeric_gcd,op_numeric_lcm))] if (cfg!(op_numeric_gcd)&&h==NX_4)||(cfg!(op_numeric_lcm)&&h==NX_5){
        if argc!=1||!is_int(args[0]){return Err(if argc!=1{ERR_BASE+28}else{ERR_BASE+268});}let other=as_int(args[0]);let mut a=n.unsigned_abs();let mut b=other.unsigned_abs();
        while b!=0{let next=a%b;a=b;b=next;}let value=if h==NX_4{a as u128}else if a==0{0}else{(n.unsigned_abs()/a) as u128*other.unsigned_abs() as u128};
        if value>INT_MAX_VALUE as u128{return Err(ERR_BASE+267);}return Ok(v_int(value as i64));
    }
    #[cfg(op_numeric_pow)] if h==NX_3{
        if argc<1||argc>2||!is_int(args[0]){return Err(if argc<1||argc>2{ERR_BASE+28}else{ERR_BASE+268});}let other=as_int(args[0]);
        if argc==2{if !is_int(args[1]){return Err(ERR_BASE+268);}let m=as_int(args[1]);if other<0{return Err(ERR_BASE+28);}if m==0{return Err(ERR_BASE+31);}let modulus=m.unsigned_abs() as i128;let mut a=(n as i128)%modulus;let mut exp=other as u64;let mut result=1%modulus;while exp>0{if exp&1!=0{result=(result*a)%modulus;}exp>>=1;if exp>0{a=(a*a)%modulus;}}let value=if m<0&&result!=0{result-modulus}else{result};if value<INT_MIN_VALUE as i128||value>INT_MAX_VALUE as i128{return Err(ERR_BASE+267);}return Ok(v_int(value as i64));}
        if other<0{return numeric_float(libm::pow(n as f64,other as f64),floats,fc);}let mut a=n;let mut exp=other as u64;let mut result=1i64;while exp>0{if exp&1!=0{result=result.checked_mul(a).ok_or(ERR_BASE+267)?;if result<INT_MIN_VALUE||result>INT_MAX_VALUE{return Err(ERR_BASE+267);}}exp>>=1;if exp>0{a=a.checked_mul(a).ok_or(ERR_BASE+267)?;}}return Ok(v_int(result));
    }
    Err(ERR_BASE+268)
}
