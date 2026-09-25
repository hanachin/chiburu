fn enum_ext_core(hash:u32)->Option<(usize,usize,usize)>{

    match hash {
#[cfg(chiburu_core_249)]
3186656602|8884370=>Some((249,0,1)), // find/detect
#[cfg(chiburu_core_162)]
2846199180=>Some((162,1,1)), // drop
#[cfg(chiburu_core_164)]
3423341186=>Some((164,0,0)), // drop_while
#[cfg(chiburu_core_166)]
171151446=>Some((166,1,1)), // take
#[cfg(chiburu_core_168)]
3085860508=>Some((168,0,0)), // take_while
#[cfg(chiburu_core_170)]
701854488=>Some((170,1,1)), // each_cons
#[cfg(chiburu_core_172)]
3817685857=>Some((172,1,1)), // each_slice
#[cfg(chiburu_core_174)]
2863684536=>Some((174,0,0)), // group_by
#[cfg(chiburu_core_176)]
1216469057=>Some((176,0,1)), // first
#[cfg(chiburu_core_178)]
967958004=>Some((178,0,1)), // count
#[cfg(chiburu_core_180)]
327239839=>Some((180,0,0)), // flat_map
#[cfg(chiburu_core_182)]
1137720747=>Some((182,0,0)), // max_by
#[cfg(chiburu_core_184)]
627135189=>Some((184,0,0)), // min_by
#[cfg(chiburu_core_186)]
1714374239=>Some((186,0,0)), // minmax
#[cfg(chiburu_core_188)]
1740526381=>Some((188,0,0)), // minmax_by
#[cfg(chiburu_core_190)]
1123673068=>Some((190,0,1)), // none?
#[cfg(chiburu_core_192)]
3683492464=>Some((192,0,1)), // one?
#[cfg(chiburu_core_194)]
515284001=>Some((194,0,1)), // all?
#[cfg(chiburu_core_196)]
4161110902=>Some((196,0,1)), // any?
#[cfg(chiburu_core_198)]
177316681=>Some((198,1,1)), // each_with_object
#[cfg(chiburu_core_200)]
4015853427=>Some((200,0,0)), // reverse_each
#[cfg(chiburu_core_202)]
2663842801=>Some((202,0,1)), // cycle
#[cfg(chiburu_core_204)]
683566373=>Some((204,0,1)), // find_index
#[cfg(chiburu_core_206)]
2877453236=>Some((206,0,255)), // zip
#[cfg(chiburu_core_208)]
770414443=>Some((208,0,0)), // to_h
#[cfg(chiburu_core_210)]
489563438=>Some((210,0,0)), // filter_map
#[cfg(chiburu_core_212)]
4171531581=>Some((212,0,0)), // tally
#[cfg(chiburu_core_214)]
1981192372=>Some((214,1,1)), // grep_v
#[cfg(chiburu_core_216)]
653749539=>Some((216,0,0)), // each_entry
_=>None}
}

#[cfg(op_object)]
fn enum_ext_receiver(recv:Value,objects:&[UserObject;MAX_OBJECTS],classes:&[UserClass;MAX_CLASSES])->bool {
    if is_array(recv)||is_hash(recv)||is_range(recv){return true;}
    if !is_user_object(recv){return false;}
    #[cfg(not(op_mixin))]
    { let _=(objects,classes); return false; }
    #[cfg(op_mixin)]
    {
    let c=objects[user_object_index(recv)].class;
    if c==NO_CLASS{return false;}
    let mut chain=[0 as ClassKey;MAX_LOOKUP_CHAIN];
    let n=build_lookup_chain(classes,c+1,&mut chain).unwrap_or(0);
    chain[..n].iter().any(|&k|k!=0&&classes[k as usize-1].hash==2267647635)
    }
}
#[cfg(not(op_object))]
fn enum_ext_receiver(recv:Value)->bool { is_array(recv)||is_hash(recv)||is_range(recv) }

macro_rules! enum_ext_receiver_for {
    ($recv:expr,$objects:expr,$classes:expr) => {{
        #[cfg(op_object)] { enum_ext_receiver($recv,$objects,$classes) }
        #[cfg(not(op_object))] { enum_ext_receiver($recv) }
    }};
}
