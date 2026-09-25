const TH_STRFTIME:u32=187738851;
#[cfg(op_time_format)] include!("time_format.rs");
const TH_NE:u32=2428715011;
const TH_NOW:u32=682728183;
const TH_NEW:u32=681154065;
const TH_AT:u32=1462048136;
const TH_GM:u32=1142979185;
const TH_UTC:u32=1033099933;
const TH_LOCAL:u32=2621662984;
const TH_MKTIME:u32=979786880;
const TH_PARSE:u32=1111180012;
const TH_ISO8601:u32=2593583855;
const TH_PLUS:u32=772578730;
const TH_MINUS:u32=671913016;
const TH_EQ:u32=2431966415;
const TH_EQL:u32=416126566;
const TH_CMP:u32=218746724;
const TH_LT:u32=957132539;
const TH_LE:u32=2499223986;
const TH_GT:u32=990687777;
const TH_GE:u32=284975636;
const TH_GETLOCAL:u32=2289340918;
const TH_LOCALTIME:u32=3779973057;
const TH_GETUTC:u32=2234042511;
const TH_GETGM:u32=1547574855;
const TH_GMTIME:u32=1143400328;
const TH_UTC_Q:u32=2445356294;
const TH_GMT_Q:u32=511864736;
const TH_DUP:u32=3543200294;
const TH_CLONE:u32=730356610;
const TH_COPY:u32=1234590049;
const TH_FREEZE:u32=818349986;
const TH_FROZEN:u32=1644352244;
const TH_TO_I:u32=753636824;
const TH_TO_F:u32=736859205;
const TH_USEC:u32=1903720885;
const TH_NSEC:u32=3262403246;
const TH_TV_NSEC:u32=3398678411;
const TH_OFFSET:u32=3664836609;
const TH_GMT_OFFSET:u32=71030819;
const TH_GMTOFF:u32=2276262188;
const TH_DST:u32=64622233;
const TH_ASCTIME:u32=1776042251;
const TH_CTIME:u32=329706515;
const TH_TO_S:u32=921413014;
const TH_INSPECT:u32=211395095;
const TH_ZONE:u32=59825223;
const TH_HASH:u32=3469047761;
const TH_YEAR:u32=2927578396;
const TH_MON:u32=3919479361;
const TH_MONTH:u32=3598321157;
const TH_DAY:u32=3830391293;
const TH_MDAY:u32=698024034;
const TH_HOUR:u32=3053661199;
const TH_MIN:u32=3381609815;
const TH_SEC:u32=3139892658;
const TH_WDAY:u32=2004419652;
const TH_YDAY:u32=1161574158;
const TH_SUNDAY:u32=1401440786;
const TH_MONDAY:u32=867319410;
const TH_TUESDAY:u32=1082831101;
const TH_WEDNESDAY:u32=3448769592;
const TH_THURSDAY:u32=245997848;
const TH_FRIDAY:u32=411050103;
const TH_SATURDAY:u32=2895816843;
// Time storage is independent of ordinary Ruby objects. No implicit reclamation.
const MAX_TIMES:usize=capacity_setting(option_env!("CHIBURU_MAX_TIMES"),256,65536);
const N_TIME_BASE:u64=100000;
const TIME_UTC:i32=i32::MIN;
const TIME_LOCAL:i32=i32::MIN+1;
#[derive(Clone,Copy)] struct TimeValue{micros:i64,zone:i32,frozen:bool}
const EMPTY_TIME:TimeValue=TimeValue{micros:0,zone:TIME_LOCAL,frozen:false};
static mut TIME_VALUES:[TimeValue;MAX_TIMES]=[EMPTY_TIME;MAX_TIMES];
static mut TIME_COUNT:usize=0;
static mut TIME_CLASS:Value=V_NIL;
#[link(wasm_import_module="chiburu_time")]
unsafe extern "C"{
 fn now()->f64;
 fn local_epoch(year:i32,month:i32,day:i32,hour:i32,minute:i32,second:i32)->f64;
 fn local_offset(seconds:f64)->i32;
 fn local_dst(seconds:f64)->i32;
}
fn is_time(v:Value)->bool{is_native(v)&&native_id(v)>=N_TIME_BASE&&native_id(v)<N_TIME_BASE+MAX_TIMES as u64}
fn time_value(v:Value)->TimeValue{unsafe{core::ptr::addr_of!(TIME_VALUES).cast::<TimeValue>().add((native_id(v)-N_TIME_BASE) as usize).read()}}
fn time_store(v:Value,t:TimeValue){unsafe{core::ptr::addr_of_mut!(TIME_VALUES).cast::<TimeValue>().add((native_id(v)-N_TIME_BASE) as usize).write(t);}}
fn time_new(t:TimeValue)->Result<Value,i64>{unsafe{
 if t.micros < -8640000000000000000 || t.micros > 8640000000000000000{return Err(ERR_BASE+287);}
 if TIME_COUNT>=MAX_TIMES{return Err(ERR_BASE+291);}let i=TIME_COUNT;TIME_COUNT+=1;
 core::ptr::addr_of_mut!(TIME_VALUES).cast::<TimeValue>().add(i).write(t);Ok(v_native(N_TIME_BASE+i as u64))
}}
fn time_number(v:Value,floats:&[f64;MAX_FLOATS],scale:i64)->Result<i64,i64>{
 if is_int(v){return as_int(v).checked_mul(scale).ok_or(ERR_BASE+287);}
 if !is_float(v){return Err(ERR_BASE+268);}let n=floats[float_index(v)];
 if !n.is_finite(){return Err(ERR_BASE+290);}
 let n=n*scale as f64;if n<(i64::MIN as f64)||n>=i64::MAX as f64{return Err(ERR_BASE+287);}
 // Seconds use floor + trunc(fraction * 1e6); the usec argument rounds.
 if scale==1000000{let value=floats[float_index(v)];let mut whole=value as i64;if value<whole as f64{whole-=1;}return whole.checked_mul(1000000).and_then(|n|n.checked_add(((value-whole as f64)*1000000.0) as i64)).ok_or(ERR_BASE+287);}
 Ok(if n>=0.0{(n+0.5) as i64}else{(n-0.5) as i64})
}
fn time_days(year:i64,month:i64,day:i64)->i64{
 let y=year-if month<=2{1}else{0};let era=y.div_euclid(400);let yo=y-era*400;
 let mp=month+if month>2{-3}else{9};let doy=(153*mp+2)/5+day-1;
 era*146097+yo*365+yo/4-yo/100+doy-719468
}
fn time_civil(days:i64)->(i64,i64,i64){
 let z=days+719468;let era=z.div_euclid(146097);let doe=z-era*146097;
 let yo=(doe-doe/1460+doe/36524-doe/146096)/365;let y=yo+era*400;
 let doy=doe-(365*yo+yo/4-yo/100);let mp=(5*doy+2)/153;
 let d=doy-(153*mp+2)/5+1;let m=mp+if mp<10{3}else{-9};(y+if m<=2{1}else{0},m,d)
}
fn time_offset(t:TimeValue)->i32{if t.zone==TIME_UTC{0}else if t.zone==TIME_LOCAL{unsafe{local_offset(t.micros.div_euclid(1000000) as f64)}}else{t.zone}}
fn time_parts(t:TimeValue)->[i64;9]{
 let sec=t.micros.div_euclid(1000000)+time_offset(t) as i64;let days=sec.div_euclid(86400);let s=sec.rem_euclid(86400);let(y,m,d)=time_civil(days);
 [y,m,d,s/3600,s/60%60,s%60,(days+4).rem_euclid(7),days-time_days(y,1,1)+1,t.micros.rem_euclid(1000000)]
}
fn time_calendar(args:&[Value],zone:i32,floats:&[f64;MAX_FLOATS])->Result<TimeValue,i64>{
 if args.is_empty()||args.len()>7{return Err(ERR_BASE+28);}let mut a=[0,1,1,0,0,0,0];
 for(i,v) in args.iter().enumerate(){a[i]=value_integer(*v,floats)?;}
 let[y,m,d,h,min,s,us]=a;
 if y< -200000||y>200000||m<1||m>12||d<1||d>31||h<0||h>24||(h==24&&(min!=0||s!=0))||min<0||min>59||s<0||s>60{return Err(ERR_BASE+28);}
 let seconds=if zone==TIME_LOCAL{let value=unsafe{local_epoch(y as i32,m as i32,d as i32,h as i32,min as i32,s as i32)};if !value.is_finite(){return Err(ERR_BASE+28);}value as i64}else{time_days(y,m,d)*86400+h*3600+min*60+s};
 let micros=seconds.checked_mul(1000000).and_then(|n|n.checked_add(us)).ok_or(ERR_BASE+287)?;
 Ok(TimeValue{micros,zone,frozen:false})
}
struct TimeText{bytes:[u8;128],used:usize}
impl core::fmt::Write for TimeText{fn write_str(&mut self,s:&str)->core::fmt::Result{if s.len()>self.bytes.len()-self.used{return Err(core::fmt::Error);}self.bytes[self.used..self.used+s.len()].copy_from_slice(s.as_bytes());self.used+=s.len();Ok(())}}
fn time_text(t:TimeValue,asctime:bool,iso:bool,precision:usize,arena:&mut usize)->Result<Value,i64>{
 use core::fmt::Write;
 let mut b=TimeText{bytes:[0;128],used:0};let a=time_parts(t);let off=time_offset(t);
 if asctime{let days=["Sun","Mon","Tue","Wed","Thu","Fri","Sat"];let months=["Jan","Feb","Mar","Apr","May","Jun","Jul","Aug","Sep","Oct","Nov","Dec"];
 write!(&mut b,"{} {} {:2} {:02}:{:02}:{:02} {:04}",days[a[6] as usize],months[(a[1]-1) as usize],a[2],a[3],a[4],a[5],a[0]).map_err(|_|ERR_BASE+272)?;
 }else{
 write!(&mut b,"{:04}-{:02}-{:02}{}{:02}:{:02}:{:02}",a[0],a[1],a[2],if iso{"T"}else{" "},a[3],a[4],a[5]).map_err(|_|ERR_BASE+272)?;
 if iso&&precision>0{let digits=[100000,10000,1000,100,10,1];b.write_str(".").map_err(|_|ERR_BASE+272)?;for i in 0..precision{let digit=if i<6{a[8]/digits[i]%10}else{0};write!(&mut b,"{}",digit).map_err(|_|ERR_BASE+272)?;}}
 if t.zone==TIME_UTC{b.write_str(if iso{"Z"}else{" UTC"}).map_err(|_|ERR_BASE+272)?;}else{let n=off.abs();write!(&mut b,"{}{}{:02}{}{:02}",if iso{""}else{" "},if off<0{"-"}else{"+"},n/3600,if iso{":"}else{""},n/60%60).map_err(|_|ERR_BASE+272)?;}
 }
 arena_put_lit(&b.bytes[..b.used],arena).ok_or(ERR_BASE+272)
}
fn time_parse_offset(v:Value)->Result<i32,i64>{
 if is_int(v){let n=as_int(v);if n<= -86400||n>=86400{return Err(ERR_BASE+28);}return Ok(n as i32);}
 if !is_str(v){return Err(ERR_BASE+268);}let n=str_len(v);
 if n==1&&str_byte(v,0)==b'Z'{return Ok(TIME_UTC);}
 if n!=6||str_byte(v,3)!=b':'||!matches!(str_byte(v,0),b'+'|b'-'){return Err(ERR_BASE+28);}
 let mut a=[0i32;4];for(i,p) in [1,2,4,5].iter().enumerate(){let b=str_byte(v,*p);if !b.is_ascii_digit(){return Err(ERR_BASE+28);}a[i]=(b-b'0') as i32;}
 let h=a[0]*10+a[1];let m=a[2]*10+a[3];if h>23||m>59{return Err(ERR_BASE+28);}Ok((h*3600+m*60)*if str_byte(v,0)==b'-'{-1}else{1})
}
fn time_parse(v:Value)->Result<TimeValue,i64>{
 if !is_str(v){return Err(ERR_BASE+268);}let n=str_len(v);if n<20||n>40{return Err(ERR_BASE+28);}
 for (i,b) in [(4,b'-'),(7,b'-'),(13,b':'),(16,b':')]{if str_byte(v,i)!=b{return Err(ERR_BASE+28);}}
 if !matches!(str_byte(v,10),b'T'|b't'|b' '){return Err(ERR_BASE+28);}
 let mut a=[0i64;6];for (k,(start,len)) in [(0,4),(5,2),(8,2),(11,2),(14,2),(17,2)].iter().enumerate(){for i in *start..start+len{let b=str_byte(v,i);if !b.is_ascii_digit(){return Err(ERR_BASE+28);}a[k]=a[k]*10+(b-b'0') as i64;}}
 let[y,m,d,h,min,s]=a;if m<1||m>12||d<1||d>31||h>23||min>59||s>59||time_civil(time_days(y,m,d))!=(y,m,d){return Err(ERR_BASE+28);}
 let mut p=19;let mut us=0;let mut digits=0;
 if p<n&&str_byte(v,p)==b'.'{p+=1;while p<n&&str_byte(v,p).is_ascii_digit(){if digits<6{us=us*10+(str_byte(v,p)-b'0') as i64;}digits+=1;p+=1;}if digits==0||digits>9{return Err(ERR_BASE+28);}for _ in digits..6{us*=10;}}
 let zone=if p+1==n&&matches!(str_byte(v,p),b'Z'|b'z'){TIME_UTC}else{if n-p!=6{return Err(ERR_BASE+28);}time_parse_offset(v_str(str_program(v),str_off(v)+p,n-p))?};
 let seconds=time_days(y,m,d)*86400+h*3600+min*60+s-if zone==TIME_UTC{0}else{zone as i64};
 Ok(TimeValue{micros:seconds*1000000+us,zone,frozen:false})
}
fn time_arithmetic(v:Value,h:u32,arg:Value,floats:&mut[f64;MAX_FLOATS],fc:&mut usize)->Result<Value,i64>{
 let mut t=time_value(v);
 if h==TH_MINUS&&is_time(arg){return numeric_float(((t.micros as i128-time_value(arg).micros as i128) as f64)/1000000.0,floats,fc);}
 let amount=time_number(arg,floats,1000000)?;
 t.micros=if h==TH_PLUS{t.micros.checked_add(amount)}else{t.micros.checked_sub(amount)}.ok_or(ERR_BASE+287)?;t.frozen=false;time_new(t)
}
fn time_call(v:Value,h:u32,args:&[Value],floats:&mut[f64;MAX_FLOATS],fc:&mut usize,arena:&mut usize)->Result<Value,i64>{
 let class=unsafe{TIME_CLASS};
 if v==class{
  if matches!(h,TH_NOW|TH_NEW)&&args.is_empty(){let n=unsafe{now()};if !n.is_finite(){return Err(ERR_BASE+287);}return time_new(TimeValue{micros:(n*1000.0) as i64,..EMPTY_TIME});}
  if h==TH_AT{if args.is_empty()||args.len()>2{return Err(ERR_BASE+28);}let a=time_number(args[0],floats,1000000)?;let b=if args.len()==2{time_number(args[1],floats,1)?}else{0};return time_new(TimeValue{micros:a.checked_add(b).ok_or(ERR_BASE+287)?,..EMPTY_TIME});}
  if matches!(h,TH_GM|TH_UTC|TH_LOCAL|TH_MKTIME|TH_NEW){return time_new(time_calendar(args,if matches!(h,TH_GM|TH_UTC){TIME_UTC}else{TIME_LOCAL},floats)?);}
  if matches!(h,TH_PARSE|TH_ISO8601){if args.len()!=1{return Err(ERR_BASE+28);}return time_new(time_parse(args[0])?);}
  return Err(ERR_BASE+28);
 }
 let mut t=time_value(v);
 #[cfg(op_time_format)] if h==TH_STRFTIME{if args.len()!=1{return Err(ERR_BASE+28);}return time_strftime(t,args[0],arena);}
 if matches!(h,TH_PLUS|TH_MINUS){if args.len()!=1{return Err(ERR_BASE+28);}return time_arithmetic(v,h,args[0],floats,fc);}
 if matches!(h,TH_EQ|TH_NE|TH_EQL|TH_CMP|TH_LT|TH_LE|TH_GT|TH_GE){
  if args.len()!=1{return Err(ERR_BASE+28);}if !is_time(args[0]){return if h==TH_CMP{Ok(V_NIL)}else if matches!(h,TH_EQ|TH_NE|TH_EQL){Ok(v_bool(h==TH_NE))}else{Err(ERR_BASE+268)};}
  let other=time_value(args[0]).micros;return Ok(match h{TH_EQ|TH_EQL=>v_bool(t.micros==other),TH_NE=>v_bool(t.micros!=other),TH_CMP=>v_int(if t.micros<other{-1}else if t.micros>other{1}else{0}),TH_LT=>v_bool(t.micros<other),TH_LE=>v_bool(t.micros<=other),TH_GT=>v_bool(t.micros>other),_=>v_bool(t.micros>=other)});
 }
 if matches!(h,TH_GETLOCAL|TH_LOCALTIME){if args.len()>1{return Err(ERR_BASE+28);}t.zone=if args.is_empty(){TIME_LOCAL}else{time_parse_offset(args[0])?};if h==TH_GETLOCAL{t.frozen=false;return time_new(t);}time_store(v,t);return Ok(v);}
 if h==TH_ISO8601{if args.len()>1{return Err(ERR_BASE+28);}let precision=if args.is_empty(){0}else{if !is_int(args[0]){return Err(ERR_BASE+268);}as_int(args[0])};if precision<0||precision>9{return Err(ERR_BASE+28);}return time_text(t,false,true,precision as usize,arena);}
 if h==TH_COPY{if args.len()!=1||!is_time(args[0]){return Err(ERR_BASE+268);}time_store(v,time_value(args[0]));return Ok(v);}
 if !args.is_empty(){return Err(ERR_BASE+28);}
 match h{
 TH_GETUTC|TH_GETGM=>{t.zone=TIME_UTC;t.frozen=false;return time_new(t);},
 TH_UTC|TH_GMTIME=>{t.zone=TIME_UTC;time_store(v,t);return Ok(v);},
 TH_UTC_Q|TH_GMT_Q=>return Ok(v_bool(t.zone==TIME_UTC)),
 TH_DUP|TH_CLONE=>{if h==TH_DUP{t.frozen=false;}return time_new(t);},
 TH_FREEZE=>{t.frozen=true;time_store(v,t);return Ok(v);},
 TH_FROZEN=>return Ok(v_bool(t.frozen)),
 TH_TO_I=>return Ok(v_int(t.micros.div_euclid(1000000))),
 TH_TO_F=>return numeric_float(t.micros as f64/1000000.0,floats,fc),
 TH_USEC=>return Ok(v_int(t.micros.rem_euclid(1000000))),
 TH_NSEC|TH_TV_NSEC=>return Ok(v_int(t.micros.rem_euclid(1000000)*1000)),
 TH_OFFSET|TH_GMT_OFFSET|TH_GMTOFF=>return Ok(v_int((if t.zone==TIME_LOCAL{-time_offset(t)}else{time_offset(t)}) as i64)),
 TH_DST=>return Ok(v_bool(t.zone==TIME_LOCAL&&unsafe{local_dst(t.micros.div_euclid(1000000) as f64)}!=0)),
 TH_ASCTIME|TH_CTIME=>return time_text(t,true,false,0,arena),
 TH_TO_S|TH_INSPECT=>return time_text(t,false,false,0,arena),
 TH_ZONE=>{if t.zone==TIME_UTC{return arena_put_lit(b"UTC",arena).ok_or(ERR_BASE+272);}use core::fmt::Write;let mut b=TimeText{bytes:[0;128],used:0};let off=time_offset(t);write!(&mut b,"{}{:02}{:02}",if off<0{"-"}else{"+"},off.abs()/3600,off.abs()/60%60).map_err(|_|ERR_BASE+272)?;return arena_put_lit(&b.bytes[..b.used],arena).ok_or(ERR_BASE+272);},
 TH_HASH=>return Ok(v_int((t.micros^(t.zone as i64))&0x0fffffffffffffff)),
 _=>{}
 }
 let a=time_parts(t);let index=match h{TH_YEAR=>0,TH_MON|TH_MONTH=>1,TH_DAY|TH_MDAY=>2,TH_HOUR=>3,TH_MIN=>4,TH_SEC=>5,TH_WDAY=>6,TH_YDAY=>7,_=>9};
 if index<9{return Ok(v_int(a[index]));}
 let day=match h{TH_SUNDAY=>0,TH_MONDAY=>1,TH_TUESDAY=>2,TH_WEDNESDAY=>3,TH_THURSDAY=>4,TH_FRIDAY=>5,TH_SATURDAY=>6,_=>return Err(ERR_BASE+26)};Ok(v_bool(a[6]==day))
}

fn time_supports(v:Value,h:u32)->bool{
 #[cfg(op_time_format)] if is_time(v)&&h==TH_STRFTIME{return true;}
if v==unsafe{TIME_CLASS}{matches!(h,TH_NOW|TH_NEW|TH_AT|TH_GM|TH_UTC|TH_LOCAL|TH_MKTIME|TH_PARSE|TH_ISO8601)}else{is_time(v)&&matches!(h,TH_UTC|TH_ISO8601|TH_PLUS|TH_MINUS|TH_EQ|TH_NE|TH_EQL|TH_CMP|TH_LT|TH_LE|TH_GT|TH_GE|TH_GETLOCAL|TH_LOCALTIME|TH_GETUTC|TH_GETGM|TH_GMTIME|TH_UTC_Q|TH_GMT_Q|TH_DUP|TH_CLONE|TH_COPY|TH_FREEZE|TH_FROZEN|TH_TO_I|TH_TO_F|TH_USEC|TH_NSEC|TH_TV_NSEC|TH_OFFSET|TH_GMT_OFFSET|TH_GMTOFF|TH_DST|TH_ASCTIME|TH_CTIME|TH_TO_S|TH_INSPECT|TH_ZONE|TH_HASH|TH_YEAR|TH_MON|TH_MONTH|TH_DAY|TH_MDAY|TH_HOUR|TH_MIN|TH_SEC|TH_WDAY|TH_YDAY|TH_SUNDAY|TH_MONDAY|TH_TUESDAY|TH_WEDNESDAY|TH_THURSDAY|TH_FRIDAY|TH_SATURDAY)}}
