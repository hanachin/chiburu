fn enumerator_builtin_method(classes:&[UserClass;MAX_CLASSES],owner:ClassKey,hash:u32)->Option<Method>{
if owner==0{return None;} let singleton=owner&SINGLETON_FLAG!=0;
let c=classes.get(((owner&!SINGLETON_FLAG)-1) as usize)?; if c.enumerator_core_base==0{return None;}
let index=match(c.hash,singleton,hash){
#[cfg(chiburu_core_367)] (4225196543,false,3465713227)=>367,
#[cfg(chiburu_core_368)] (4225196543,false,343580968)=>368,
#[cfg(chiburu_core_369)] (4225196543,false,1234590049)=>369,
#[cfg(chiburu_core_370)] (4225196543,false,790230806)=>370,
#[cfg(chiburu_core_372)] (4225196543,false,3438994214)=>372,
#[cfg(chiburu_core_373)] (4225196543,false,1894166873)=>373,
#[cfg(chiburu_core_373)] (4225196543,false,177316681)=>373,
#[cfg(chiburu_core_375)] (4225196543,false,619415872)=>375,
#[cfg(chiburu_core_375)] (4225196543,false,1868071667)=>375,
#[cfg(chiburu_core_377)] (4225196543,false,211395095)=>377,
#[cfg(chiburu_core_378)] (4225196543,false,597743964)=>378,
#[cfg(chiburu_core_379)] (4225196543,false,1333387371)=>379,
#[cfg(chiburu_core_382)] (4225196543,false,1555467752)=>382,
#[cfg(chiburu_core_383)] (4225196543,false,3555723001)=>383,
#[cfg(chiburu_core_384)] (4225196543,false,2937389342)=>384,
#[cfg(chiburu_core_385)] (4225196543,false,2872403493)=>385,
#[cfg(chiburu_core_386)] (4225196543,false,3658559150)=>386,
#[cfg(chiburu_core_387)] (2474216290,false,3465713227)=>387,
#[cfg(chiburu_core_388)] (2474216290,false,343580968)=>388,
#[cfg(chiburu_core_389)] (2249505273,false,3465713227)=>389,
#[cfg(chiburu_core_390)] (2249505273,false,1821831854)=>390,
#[cfg(chiburu_core_391)] (2249505273,false,2516001605)=>391,
#[cfg(chiburu_core_392)] (4225196543,true,4131937263)=>392,
#[cfg(chiburu_core_395)] (2267647635,false,2877453236)=>395,
#[cfg(chiburu_core_399)] (2267647635,false,2160016834)=>399,
#[cfg(chiburu_core_402)] (2267647635,false,1312130040)=>402,
_=>return None,};
let mut m=EMPTY_METHOD;m.class=owner;m.hash=hash;m.irep=(c.enumerator_core_base as usize-1+core_index(index)) as IrepId;
#[cfg(op_alias)] {m.origin_class=owner;m.origin_hash=hash;}Some(m)}
fn enumerator_helper(hash:u32)->Option<usize>{match hash{
#[cfg(chiburu_core_394)] 2588925151=>Some(394),
#[cfg(chiburu_core_395)] 2877453236=>Some(395),
#[cfg(chiburu_core_399)] 2160016834=>Some(399),
#[cfg(chiburu_core_402)] 1312130040=>Some(402),
#[cfg(chiburu_core_405)] 3723446379=>Some(405),
_=>None}}
