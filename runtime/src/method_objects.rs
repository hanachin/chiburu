// Immutable snapshots share the existing object-count bound, with no default increase.
const N_METHOD_OBJECT_BASE:u64=8000;
#[derive(Clone,Copy)]
struct MethodObject { method:Method, receiver:Value, owner:Value, name:u32, kind:u8, unbound:bool, lookup:ClassKey }
const EMPTY_METHOD_OBJECT:MethodObject=MethodObject{method:EMPTY_METHOD,receiver:V_NIL,owner:V_NIL,name:0,kind:0,unbound:false,lookup:0};
static mut METHOD_OBJECTS:[MethodObject;MAX_OBJECTS]=[EMPTY_METHOD_OBJECT;MAX_OBJECTS];
static mut METHOD_OBJECT_COUNT:usize=0;
fn is_method_object(v:Value)->bool{is_native(v)&&(N_METHOD_OBJECT_BASE..N_METHOD_OBJECT_BASE+MAX_OBJECTS as u64).contains(&native_id(v))}
fn method_object(v:Value)->MethodObject{unsafe{core::ptr::addr_of!(METHOD_OBJECTS).cast::<MethodObject>().add((native_id(v)-N_METHOD_OBJECT_BASE) as usize).read()}}
fn method_object_new(value:MethodObject)->Result<Value,i64>{unsafe{if METHOD_OBJECT_COUNT>=MAX_OBJECTS{return Err(ERR_BASE+115);}let i=METHOD_OBJECT_COUNT;METHOD_OBJECT_COUNT+=1;core::ptr::addr_of_mut!(METHOD_OBJECTS).cast::<MethodObject>().add(i).write(value);Ok(v_native(N_METHOD_OBJECT_BASE+i as u64))}}
fn method_object_equal(a:MethodObject,b:MethodObject)->bool{a.unbound==b.unbound&&(a.unbound||a.receiver==b.receiver)&&a.owner==b.owner&&a.kind==b.kind&&if a.kind==0{a.method.irep==b.method.irep&&a.method.body==b.method.body&&a.method.attr_ivar==b.method.attr_ivar}else if a.kind==1{a.method.hash==b.method.hash}else{a.name==b.name}}
fn method_object_owner(m:Method,recv:Value,classes:&mut[UserClass;MAX_CLASSES],count:&mut usize)->Result<Value,i64>{
 let k=m.class;
 if k==0{return Ok(v_native(N_OBJECT_CLASS));}
 if k&NATIVE_CLASS_FLAG!=0 && k&SINGLETON_FLAG==0{return Ok(if (k&CLASS_PAYLOAD_MASK)==13{v_native(N_OBJECT_CLASS)}else{v_native(6000+(k&CLASS_PAYLOAD_MASK) as u64)});}
 if k&OBJECT_SINGLETON_FLAG==OBJECT_SINGLETON_FLAG{
  let ci=if let Some(i)=(0..*count).find(|&i|classes[i].attached_valid&&classes[i].attached==recv){i}else{if *count>=MAX_CLASSES{return Err(ERR_BASE+55);}let i=*count;*count+=1;let mut c=EMPTY_USER_CLASS;c.attached=recv;c.attached_valid=true;classes[i]=c;i};
  return Ok(v_user_class(ci));
 }
 if k&SINGLETON_FLAG!=0{return Ok(v_user_sclass((k&CLASS_PAYLOAD_MASK) as usize-1));}
 Ok(v_user_class(k as usize-1))
}
fn method_object_binding(m:MethodObject,v:Value,objects:&[UserObject;MAX_OBJECTS],classes:&[UserClass;MAX_CLASSES])->bool{
 if is_user_sclass(m.owner){return v==v_user_class(user_sclass_index(m.owner));}
 if is_user_class(m.owner){let c=classes[user_class_index(m.owner)];if c.attached_valid{return v==c.attached;}if c.is_module!=0{return true;}let key=if is_user_object(v){let c=objects[user_object_index(v)].class;if c==NO_CLASS{0}else{c+1}}else{collection_class(v)};let mut chain=[0 as ClassKey;MAX_LOOKUP_CHAIN];let n=build_lookup_chain(classes,key,&mut chain).unwrap_or(0);return chain[..n].contains(&((user_class_index(m.owner)+1) as ClassKey));}
 m.owner==v_native(N_OBJECT_CLASS)||m.owner==v_native(18)||m.owner==v_native(6018)||reflect_class(v,objects,classes)==m.owner
}

const MO_METHOD :u32=2873489200;
const MO_INSTANCE_METHOD :u32=2489972862;
const MO_SINGLETON_METHOD :u32=3418680654;
const MO___VM_METHOD_LOOKUP :u32=2574226313;
const MO___VM_MISSING_METHOD :u32=4137949215;
const MO_METHOD_CLASS :u32=2560804688;
const MO_UNBOUNDMETHOD :u32=2703893063;
const MO_CALL :u32=3018949801;
const MO_BIND :u32=3344129838;
const MO_BIND_CALL :u32=3446416435;
const MO_UNBIND :u32=3200005081;
const MO_OWNER :u32=4117187796;
const MO_RECEIVER :u32=1789683312;
const MO_NAME :u32=2369371622;
const MO_SUPER_METHOD :u32=2145050004;
const MO_ARITY :u32=1050066298;
const MO_PARAMETERS :u32=1218784985;
const MO_SOURCE_LOCATION :u32=2200748902;
const MO_CLONE :u32=730356610;
const MO_DUP :u32=3543200294;
const MO_EQL_P :u32=416126566;
const MO_INSPECT :u32=211395095;
const MO_TO_S :u32=921413014;
const MO_TO_PROC :u32=1672610821;
const MO_LL :u32=2516001605;
const MO_RR :u32=335308493;
