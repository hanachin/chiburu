// Bounded fifteen-digit conversion with mruby-compatible decimal normalization.
fn float_text(value:f64,used:&mut usize)->Result<Value,i64>{
    if value.is_nan(){return arena_put_lit(b"NaN",used).ok_or(ERR_BASE+272);}
    if value.is_infinite(){return arena_put_lit(if value.is_sign_negative(){b"-Infinity"}else{b"Infinity"},used).ok_or(ERR_BASE+272);}
    let negative=value.is_sign_negative();let value=if negative{-value}else{value};
    let mut mantissa=value;let mut exponent=0i32;
    let powers=[(256,1e256,1e-256),(128,1e128,1e-128),(64,1e64,1e-64),(32,1e32,1e-32),(16,1e16,1e-16),(8,1e8,1e-8),(4,1e4,1e-4),(2,1e2,1e-2),(1,1e1,1e-1)];
    if value!=0.0{
        if value<1.0{
            for (power,up,down) in powers{if mantissa<down{mantissa*=up;exponent-=power;}}
            if mantissa<1.0{if mantissa>=0.999999999995{mantissa=1.0;}else{mantissa*=10.0;exponent-=1;}}
        }else{
            for (power,_up,down) in powers{if mantissa>=_up{mantissa*=down;exponent+=power;}}
            if mantissa>=10.0{mantissa*=0.1;exponent+=1;}
        }
    }
    // The notation is selected before carrying the final rounded digit.
    let fixed=exponent>=-4&&exponent<15;
    let mut digits=[b'0';15];
    for digit in &mut digits{let d=(mantissa as u8).min(9);*digit=b'0'+d;mantissa=(mantissa-d as f64)*10.0;}
    if mantissa>=5.0{
        let mut carry=true;
        for digit in digits.iter_mut().rev(){if *digit==b'9'{*digit=b'0';}else{*digit+=1;carry=false;break;}}
        if carry{digits[0]=b'1';exponent+=1;}
    }
    let mut n=digits.len();while n>1&&digits[n-1]==b'0'{n-=1;}
    let mut out=[0u8;48];let mut size=0;
    if negative{out[size]=b'-';size+=1;}
    if fixed{
        let point=exponent+1;
        if point<=0{
            out[size]=b'0';out[size+1]=b'.';size+=2;
            for _ in 0..-point{out[size]=b'0';size+=1;}
            for i in 0..n{out[size]=digits[i];size+=1;}
        }else{
            for i in 0..point as usize{out[size]=if i<n{digits[i]}else{b'0'};size+=1;}
            out[size]=b'.';size+=1;
            if n<=point as usize{out[size]=b'0';size+=1;}
            else{for i in point as usize..n{out[size]=digits[i];size+=1;}}
        }
    }else{
        out[size]=digits[0];out[size+1]=b'.';size+=2;
        if n==1{out[size]=b'0';size+=1;}else{for i in 1..n{out[size]=digits[i];size+=1;}}
        out[size]=b'e';out[size+1]=if exponent<0{b'-'}else{b'+'};size+=2;
        let e=exponent.unsigned_abs();if e>=100{out[size]=b'0'+(e/100) as u8;size+=1;}
        out[size]=b'0'+((e/10)%10) as u8;out[size+1]=b'0'+(e%10) as u8;size+=2;
    }
    arena_put_lit(&out[..size],used).ok_or(ERR_BASE+272)
}

