// Locale-independent C-locale directives; byte/NUL-preserving output.
fn time_strftime(t:TimeValue,format:Value,arena:&mut usize)->Result<Value,i64>{
 use core::fmt::Write;
 if !is_str(format){return Err(ERR_BASE+268);}let start=*arena;let a=time_parts(t);let mut p=0;
 let weekdays=["Sunday","Monday","Tuesday","Wednesday","Thursday","Friday","Saturday"];
 let months=["January","February","March","April","May","June","July","August","September","October","November","December"];
 while p<str_len(format){
  let mut b=TimeText{bytes:[0;128],used:0};let first=str_byte(format,p);p+=1;
  if first!=b'%'||p==str_len(format){b.bytes[0]=first;b.used=1;}else{
   let mut pad=0u8;let mut upper=false;let mut width=0usize;
   while p<str_len(format)&&matches!(str_byte(format,p),b'-'|b'_'|b'0'|b'^'|b'#'){let c=str_byte(format,p);if c==b'^'{upper=true;}else{pad=c;}p+=1;}
   while p<str_len(format)&&str_byte(format,p).is_ascii_digit(){width=width*10+(str_byte(format,p)-b'0') as usize;if width>127{return Err(ERR_BASE+28);}p+=1;}
   if p<str_len(format)&&matches!(str_byte(format,p),b'E'|b'O'){p+=1;}
   if p>=str_len(format){return Err(ERR_BASE+28);}let c=str_byte(format,p);p+=1;
   let twelve=if a[3]%12==0{12}else{a[3]%12};
   let days=time_days(a[0],a[1],a[2]);let thursday=days+3-(a[6]+6)%7;let iso_year=time_civil(thursday).0;let iso_week=(thursday-time_days(iso_year,1,1))/7+1;
   let number=match c{b'Y'=>Some((a[0],4)),b'y'=>Some((a[0].rem_euclid(100),2)),b'C'=>Some((a[0].div_euclid(100),2)),b'm'=>Some((a[1],2)),b'd'|b'e'=>Some((a[2],2)),b'H'|b'k'=>Some((a[3],2)),b'I'|b'l'=>Some((twelve,2)),b'M'=>Some((a[4],2)),b'S'=>Some((a[5],2)),b'j'=>Some((a[7],3)),b'w'=>Some((a[6],1)),b'u'=>Some((if a[6]==0{7}else{a[6]},1)),b'U'=>Some(((a[7]+6-a[6])/7,2)),b'W'=>Some(((a[7]+6-(a[6]+6)%7)/7,2)),b'G'=>Some((iso_year,4)),b'g'=>Some((iso_year.rem_euclid(100),2)),b'V'=>Some((iso_week,2)),b's'=>Some((t.micros.div_euclid(1000000),1)),_=>None};
   let result=if let Some((n,default_width))=number{
    let width=if pad==b'-'{0}else if width!=0{width}else{default_width};
    if pad==b'_'||(pad==0&&matches!(c,b'e'|b'k'|b'l')){write!(&mut b,"{:width$}",n,width=width)}else{write!(&mut b,"{:0width$}",n,width=width)}
   }else{match c{
    b'a'=>b.write_str(&weekdays[a[6] as usize][..3]),b'A'=>b.write_str(weekdays[a[6] as usize]),b'b'|b'h'=>b.write_str(&months[(a[1]-1) as usize][..3]),b'B'=>b.write_str(months[(a[1]-1) as usize]),
    b'p'=>b.write_str(if a[3]<12{"AM"}else{"PM"}),b'P'=>b.write_str(if a[3]<12{"am"}else{"pm"}),
    b'F'=>write!(&mut b,"{:04}-{:02}-{:02}",a[0],a[1],a[2]),b'D'|b'x'=>write!(&mut b,"{:02}/{:02}/{:02}",a[1],a[2],a[0].rem_euclid(100)),
    b'T'|b'X'=>write!(&mut b,"{:02}:{:02}:{:02}",a[3],a[4],a[5]),b'R'=>write!(&mut b,"{:02}:{:02}",a[3],a[4]),b'r'=>write!(&mut b,"{:02}:{:02}:{:02} {}",twelve,a[4],a[5],if a[3]<12{"AM"}else{"PM"}),
    b'c'=>write!(&mut b,"{} {} {:2} {:02}:{:02}:{:02} {:04}",&weekdays[a[6] as usize][..3],&months[(a[1]-1) as usize][..3],a[2],a[3],a[4],a[5],a[0]),
    b'z'=>{let off=time_offset(t);write!(&mut b,"{}{:02}{:02}",if off<0{"-"}else{"+"},off.abs()/3600,off.abs()/60%60)},
    b'Z'=>{if t.zone==TIME_UTC{b.write_str("GMT")}else{let off=time_offset(t);write!(&mut b,"{}{:02}{:02}",if off<0{"-"}else{"+"},off.abs()/3600,off.abs()/60%60)}},
    b'%'=>b.write_str("%"),b'n'=>b.write_str("\n"),b't'=>b.write_str("\t"),_=>{b.bytes[0]=b'%';b.bytes[1]=c;b.used=2;Ok(())}
   }};result.map_err(|_|ERR_BASE+272)?;
   if upper{for byte in &mut b.bytes[..b.used]{*byte=byte.to_ascii_uppercase();}}
  }
  if *arena-start+b.used>4096||!arena_reserve(*arena,b.used){return Err(ERR_BASE+272);}
  unsafe{core::ptr::copy_nonoverlapping(b.bytes.as_ptr(),arena_ptr().add(*arena),b.used);}*arena+=b.used;
 }
 Ok(v_str(false,start,*arena-start))
}
