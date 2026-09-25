{
let ci=match class_get_or_add(&mut user_classes,&mut user_class_count,237643024,0,true,0){Some(i)=>i,None=>return ERR_BASE+118};
for (hash,value) in [(3444075761,encoding_values[0]),(2941518778,encoding_values[1]),(1592469244,encoding_values[1])]{if !constant_set(&mut constants,&mut constant_count,(ci+1) as ClassKey,hash,value){return ERR_BASE+282;}}
}
