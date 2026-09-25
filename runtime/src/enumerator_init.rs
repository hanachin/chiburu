{
let base=ni-ITER_IREPS.len();
let enumerable_ci=match class_get_or_add(&mut user_classes,&mut user_class_count,2267647635,0,true,0){Some(i)=>i,None=>return ERR_BASE+118};
user_classes[enumerable_ci].enumerator_core_base=(base+1) as IrepId;
let enumerator_ci=match class_get_or_add(&mut user_classes,&mut user_class_count,4225196543,0,false,0){Some(i)=>i,None=>return ERR_BASE+118};
user_classes[enumerator_ci].enumerator_core_base=(base+1) as IrepId;
if !mixin_add(&mut user_classes,(enumerator_ci+1) as ClassKey,(enumerable_ci+1) as ClassKey,false){return ERR_BASE+118;}
let generator_ci=match class_get_or_add(&mut user_classes,&mut user_class_count,2474216290,0,false,(enumerator_ci+1) as ClassKey){Some(i)=>i,None=>return ERR_BASE+118};
user_classes[generator_ci].enumerator_core_base=(base+1) as IrepId;
if !mixin_add(&mut user_classes,(generator_ci+1) as ClassKey,(enumerable_ci+1) as ClassKey,false){return ERR_BASE+118;}
let yielder_ci=match class_get_or_add(&mut user_classes,&mut user_class_count,2249505273,0,false,(enumerator_ci+1) as ClassKey){Some(i)=>i,None=>return ERR_BASE+118};
user_classes[yielder_ci].enumerator_core_base=(base+1) as IrepId;
}
