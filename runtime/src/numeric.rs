// Native numeric operations. Public entry points are feature-gated per method.
fn numeric_method(recv:Value,h:u32,argc:usize,kw:usize,arg:Value,floats:&mut[f64;MAX_FLOATS],count:&mut usize,arena:&mut usize,objs:&mut ArrayObjects,objects:&mut usize,elems:&mut ArrayValues,used:&mut usize)->Option<Result<Value,i64>>{
    if !numeric_supports(recv,h){return None;}
    Some((||{
        if kw!=0{return Err(ERR_BASE+28);}

        #[cfg(chiburu_core_64)] if h==H_INFINITE{
            if argc!=0{return Err(ERR_BASE+28);}
            return Ok(if is_int(recv){V_NIL}else{let n=floats[float_index(recv)];if n.is_infinite(){v_int(if n<0.0{-1}else{1})}else{V_NIL}});
        }
        #[cfg(op_numeric_next)] if h==H_NEXT{
            if argc!=0||!is_int(recv){return Err(if argc!=0{ERR_BASE+28}else{ERR_BASE+268});}
            let n=as_int(recv);if n==INT_MAX_VALUE{return Err(ERR_BASE+267);}return Ok(v_int(n+1));
        }
        #[cfg(op_numeric_succ)] if h==H_SUCC{
            if argc!=0||!is_int(recv){return Err(if argc!=0{ERR_BASE+28}else{ERR_BASE+268});}
            let n=as_int(recv);if n==INT_MAX_VALUE{return Err(ERR_BASE+267);}return Ok(v_int(n+1));
        }
        #[cfg(op_numeric_radix)] if h==H_TO_S{
            if !is_int(recv)||argc>1{return Err(if argc>1{ERR_BASE+28}else{ERR_BASE+268});}
            let base=if argc==0{10}else{if !is_int(arg){return Err(ERR_BASE+268);}as_int(arg)};
            if base<2||base>36{return Err(ERR_BASE+28);}
            let n=as_int(recv);let mut mag=n.unsigned_abs();let mut buf=[0u8;66];let mut at=buf.len();
            loop{at-=1;let d=(mag%base as u64) as u8;buf[at]=if d<10{b'0'+d}else{b'a'+d-10};mag/=base as u64;if mag==0{break;}}
            if n<0{at-=1;buf[at]=b'-';}return arena_put_lit(&buf[at..],arena).ok_or(ERR_BASE+272);
        }

        #[cfg(any(op_numeric_ceil,op_numeric_floor,op_numeric_round,op_numeric_truncate))] if
            (cfg!(op_numeric_ceil)&&h==H_CEIL)||
            (cfg!(op_numeric_floor)&&h==H_FLOOR)||
            (cfg!(op_numeric_round)&&h==H_ROUND)||
            (cfg!(op_numeric_truncate)&&h==H_TRUNCATE){
            if argc>1{return Err(ERR_BASE+28);}
            let digits=if argc==0{0}else{if !is_int(arg){return Err(ERR_BASE+268);}as_int(arg)};
            if is_int(recv)&&digits>=0{return Ok(recv);}
            let x=if is_int(recv){as_int(recv) as f64}else{floats[float_index(recv)]};
            if !x.is_finite(){return if digits>0{Ok(recv)}else{Err(ERR_BASE+290)};}
            let round=|n:f64|{
                #[cfg(op_numeric_ceil)] if h==H_CEIL{return libm::ceil(n);}
                #[cfg(op_numeric_floor)] if h==H_FLOOR{return libm::floor(n);}
                #[cfg(op_numeric_truncate)] if h==H_TRUNCATE{return libm::trunc(n);}
                #[cfg(op_numeric_round)] {return libm::round(n);}
                #[allow(unreachable_code)] n
            };
            if digits>0{
                let scale=libm::pow(10.0,digits as f64);let scaled=x*scale;
                if !scaled.is_finite(){return Ok(recv);}
                return numeric_float(round(scaled)/scale,floats,count);
            }
            let scale=libm::pow(10.0,-(digits as f64));let n=if scale.is_infinite(){0.0}else{round(x/scale)*scale};
            if n<INT_MIN_VALUE as f64||n>=-(INT_MIN_VALUE as f64){return Err(ERR_BASE+267);}return Ok(v_int(n as i64));
        }

        #[cfg(op_numeric_quo)] if h==H_QUO{
            if argc!=1{return Err(ERR_BASE+28);}
            if !is_int(arg)&&!is_float(arg){return Err(ERR_BASE+268);}
            let x=if is_int(recv){as_int(recv) as f64}else{floats[float_index(recv)]};
            let y=if is_int(arg){as_int(arg) as f64}else{floats[float_index(arg)]};
            return numeric_float(x/y,floats,count);
        }

        #[cfg(any(op_numeric_divmod,op_numeric_mod))] if
            (cfg!(op_numeric_divmod)&&h==H_DIVMOD)||
            (cfg!(op_numeric_mod)&&h==H_NUM_MOD){
            if argc!=1{return Err(ERR_BASE+28);}
            #[cfg(op_numeric_mod)] if h==H_NUM_MOD&&is_int(recv)&&as_int(recv)==0{return Ok(recv);}
            if !is_int(arg)&&!is_float(arg){return Err(ERR_BASE+268);}
            if is_int(recv)&&is_int(arg){
                let x=as_int(recv);let y=as_int(arg);let (q,r)=integer_floor_divmod(x,y)?;
                #[cfg(op_numeric_mod)] if h==H_NUM_MOD{return Ok(v_int(r));}
                if q<INT_MIN_VALUE||q>INT_MAX_VALUE{return Err(ERR_BASE+267);}
                return array_from_values(&[v_int(q),v_int(r)],objs,objects,elems,used);
            }
            let x=if is_int(recv){as_int(recv) as f64}else{floats[float_index(recv)]};
            let y=if is_int(arg){as_int(arg) as f64}else{floats[float_index(arg)]};
            let mut r=numeric_remainder(x,y);if r!=0.0&&(r<0.0)!=(y<0.0){r+=y;}
            #[cfg(op_numeric_mod)] if h==H_NUM_MOD{return numeric_float(r,floats,count);}
            let q=numeric_float(libm::floor(x/y),floats,count)?;let r=numeric_float(r,floats,count)?;
            return array_from_values(&[q,r],objs,objects,elems,used);
        }
        Err(ERR_BASE+268)
    })())
}
const H_CEIL:u32=1659167240;
const H_FLOOR:u32=3102149661;
const H_ROUND:u32=1326178875;
const H_TRUNCATE:u32=1111263159;
const H_NEXT:u32=1555467752;
const H_SUCC:u32=488765235;
const H_QUO:u32=3823188204;
const H_DIVMOD:u32=351965948;
const H_NUM_MOD:u32=537692064;
const H_INFINITE:u32=1344482102;

// Binary long division of significands avoids 128-bit division helpers on wasm.
#[cfg(any(op_numeric_divmod,op_numeric_mod))]
fn numeric_remainder(x:f64,y:f64)->f64 {
    let sign=x.to_bits() & (1u64<<63);
    let mut a=x.to_bits() & !(1u64<<63);let mut b=y.to_bits() & !(1u64<<63);
    if b==0 || !x.is_finite() || y.is_nan(){return f64::NAN;}
    if a<b{return x;}if a==b{return f64::from_bits(sign);}
    let mut ae=(a>>52) as i32;let mut be=(b>>52) as i32;
    a &= (1u64<<52)-1;b &= (1u64<<52)-1;
    if ae==0{ae=1;while a<(1u64<<52){a<<=1;ae-=1;}}else{a|=1u64<<52;}
    if be==0{be=1;while b<(1u64<<52){b<<=1;be-=1;}}else{b|=1u64<<52;}
    while ae>be{if a>=b{a-=b;}if a==0{return f64::from_bits(sign);}a<<=1;ae-=1;}
    if a>=b{a-=b;}if a==0{return f64::from_bits(sign);}
    while a<(1u64<<52){a<<=1;ae-=1;}
    if ae>0{a=(a- (1u64<<52))|((ae as u64)<<52);}else{a>>=(1-ae) as u32;}
    f64::from_bits(sign|a)
}

fn numeric_supports(v:Value,h:u32)->bool {
    if !is_int(v)&&!is_float(v){return false;}
    (cfg!(op_numeric_ceil)&&h==H_CEIL) ||
    (cfg!(op_numeric_floor)&&h==H_FLOOR) ||
    (cfg!(op_numeric_round)&&h==H_ROUND) ||
    (cfg!(op_numeric_truncate)&&h==H_TRUNCATE) ||
    (cfg!(op_numeric_next)&&is_int(v)&&h==H_NEXT) ||
    (cfg!(op_numeric_succ)&&is_int(v)&&h==H_SUCC) ||
    (cfg!(op_numeric_radix)&&is_int(v)&&h==H_TO_S) ||
    (cfg!(op_numeric_quo)&&h==H_QUO) ||
    (cfg!(op_numeric_divmod)&&h==H_DIVMOD) ||
    (cfg!(op_numeric_mod)&&h==H_NUM_MOD) ||
    (cfg!(chiburu_core_64)&&h==H_INFINITE)
}
