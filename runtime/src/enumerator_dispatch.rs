{
#[cfg(op_enum_external)] {
macro_rules! enum_swap {($slot:expr)=>{{let slot=$slot;
 {core::mem::swap(&mut regs, &mut enum_contexts[slot].regs);}
#[cfg(op_method_visibility_state)] {core::mem::swap(&mut frame_visibility, &mut enum_contexts[slot].frame_visibility);}
 {core::mem::swap(&mut frame_irep, &mut enum_contexts[slot].frame_irep);}
 {core::mem::swap(&mut frame_pc, &mut enum_contexts[slot].frame_pc);}
 {core::mem::swap(&mut frame_ret, &mut enum_contexts[slot].frame_ret);}
#[cfg(op_kernel_hooks)] {core::mem::swap(&mut frame_return_filter, &mut enum_contexts[slot].frame_return_filter);}
 {core::mem::swap(&mut frame_argc, &mut enum_contexts[slot].frame_argc);}
#[cfg(op_super)] {core::mem::swap(&mut frame_orig_args, &mut enum_contexts[slot].frame_orig_args);}
#[cfg(op_keywords)] {core::mem::swap(&mut frame_kw_count, &mut enum_contexts[slot].frame_kw_count);}
#[cfg(op_keywords)] {core::mem::swap(&mut frame_kw_keys, &mut enum_contexts[slot].frame_kw_keys);}
#[cfg(op_keywords)] {core::mem::swap(&mut frame_kw_vals, &mut enum_contexts[slot].frame_kw_vals);}
#[cfg(op_keywords)] {core::mem::swap(&mut frame_kw_used, &mut enum_contexts[slot].frame_kw_used);}
#[cfg(op_keywords)] {core::mem::swap(&mut frame_kw_declared_count, &mut enum_contexts[slot].frame_kw_declared_count);}
#[cfg(op_keywords)] {core::mem::swap(&mut frame_kw_declared, &mut enum_contexts[slot].frame_kw_declared);}
#[cfg(op_keywords)] {core::mem::swap(&mut frame_kwrest_reg, &mut enum_contexts[slot].frame_kwrest_reg);}
#[cfg(op_keywords)] {core::mem::swap(&mut frame_kw_declared_total, &mut enum_contexts[slot].frame_kw_declared_total);}
 {core::mem::swap(&mut frame_target, &mut enum_contexts[slot].frame_target);}
#[cfg(op_object)] {core::mem::swap(&mut frame_new_result, &mut enum_contexts[slot].frame_new_result);}
#[cfg(op_object)] {core::mem::swap(&mut frame_method_class, &mut enum_contexts[slot].frame_method_class);}
#[cfg(op_object)] {core::mem::swap(&mut frame_method_hash, &mut enum_contexts[slot].frame_method_hash);}
#[cfg(op_mixin)] {core::mem::swap(&mut frame_lookup_class, &mut enum_contexts[slot].frame_lookup_class);}
#[cfg(op_closure)] {core::mem::swap(&mut frame_upenv, &mut enum_contexts[slot].frame_upenv);}
#[cfg(op_closure)] {core::mem::swap(&mut frame_own_env, &mut enum_contexts[slot].frame_own_env);}
#[cfg(op_closure)] {core::mem::swap(&mut frame_proc, &mut enum_contexts[slot].frame_proc);}
#[cfg(op_closure)] {core::mem::swap(&mut frame_token, &mut enum_contexts[slot].frame_token);}
#[cfg(op_instance_exec)] {core::mem::swap(&mut frame_native_block, &mut enum_contexts[slot].frame_native_block);}
#[cfg(op_blkpush)] {core::mem::swap(&mut frame_block, &mut enum_contexts[slot].frame_block);}
#[cfg(op_kernel_blocks)] {core::mem::swap(&mut frame_block_query, &mut enum_contexts[slot].frame_block_query);}
#[cfg(op_exception)] {core::mem::swap(&mut pending_exc, &mut enum_contexts[slot].pending_exc);}
#[cfg(op_exception)] {core::mem::swap(&mut pending_unwind, &mut enum_contexts[slot].pending_unwind);}
#[cfg(op_exception)] {core::mem::swap(&mut pending_unwind_owner, &mut enum_contexts[slot].pending_unwind_owner);}
#[cfg(op_exception)] {core::mem::swap(&mut pending_unwind_value, &mut enum_contexts[slot].pending_unwind_value);}
#[cfg(op_exception)] {core::mem::swap(&mut pending_unwind_final, &mut enum_contexts[slot].pending_unwind_final);}
#[cfg(op_exception)] {core::mem::swap(&mut pending_unwind_ret, &mut enum_contexts[slot].pending_unwind_ret);}
#[cfg(all(op_exception,op_inherited,op_dynamic_class))] {core::mem::swap(&mut pending_class_completion, &mut enum_contexts[slot].pending_class_completion);}
 {core::mem::swap(&mut depth, &mut enum_contexts[slot].depth);}
}};}
macro_rules! enum_switch {($target:expr)=>{{
let target=$target;
if frame_own_env[depth]!=NO_ENV {env_sync_from_frame(&regs,depth,ir.nregs as usize,frame_own_env[depth] as usize,&mut env_values);}
enum_swap!(enum_current);enum_swap!(target);enum_current=target;
for d in 0..=depth {if frame_own_env[d]!=NO_ENV {let i=irep_get(ireps,frame_irep[d] as usize);env_sync_to_frame(&mut regs,d,i.nregs as usize,frame_own_env[d] as usize,&env_values);}}
}};}

if hash==1088723628 {
 if argc!=2||packed_args {raise_arity!(argc,2,2);}
 let runner=reg_get(&regs,depth,a+1);let feed=reg_get(&regs,depth,a+2);
 let existing=(1..enum_contexts.len()).find(|&i|enum_contexts[i].owner==recv);
 let slot=match existing {Some(i)=>i,None=>match (1..enum_contexts.len()).find(|&i|enum_contexts[i].owner==V_NIL){Some(i)=>i,None=>{let msg=arena_put_lit(b"Enumerator context capacity exceeded",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(103,msg,297);}}};
 let mut ancestor=enum_current; loop {if ancestor==slot {let msg=arena_put_lit(b"Enumerator already running",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(103,msg,297);}if ancestor==0{break;}ancestor=enum_contexts[ancestor].parent;}
 enum_contexts[slot].owner=recv;enum_contexts[slot].parent=enum_current;
 enum_contexts[enum_current].dest=a;frame_pc[depth]=pc as u32;
 enum_switch!(slot);
 if existing.is_some(){let dest=enum_contexts[slot].dest;reg_set(&mut regs,depth,dest,feed);continue 'vm;}
 let m=Method{irep:as_proc(runner) as IrepId,body:runner,..EMPTY_METHOD};
 let self_value=env_values[closure_env(runner)*MAX_REGS];
 invoke_ruby!(m,self_value,&[],0,0);
}
if hash==1752568452 || hash==313864912 {
 if enum_current==0 {let msg=arena_put_lit(b"no Enumerator context",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(103,msg,297);}
 let finishing=hash==313864912;
 if argc!=if finishing{2}else{1}||packed_args{raise_arity!(argc,if finishing{2}else{1},if finishing{2}else{1});}
 let value=reg_get(&regs,depth,a+1);let error=if finishing{reg_get(&regs,depth,a+2)}else{V_FALSE};
 let result=string_result!(array_from_values(&[v_bool(finishing),value,error],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));
 let old=enum_current;let parent=enum_contexts[old].parent;enum_contexts[old].dest=a;frame_pc[depth]=pc as u32;
 enum_switch!(parent);
 if finishing{enum_contexts[old]=EMPTY_ENUM_CONTEXT;}
 let dest=enum_contexts[parent].dest;reg_set(&mut regs,depth,dest,result);continue 'vm;
}
if hash==1739686447 {
 if argc!=1 {raise_arity!(argc,1,1);}
 let msg=arena_put_lit(b"iteration reached an end",&mut arena_used_now).unwrap_or(V_NIL);
 let ex=string_result!(exception_new(121,msg,&mut exception_messages,&mut exception_count).ok_or(ERR_BASE+274));
 exception_args[((native_id(ex)-N_MESSAGE_BASE)%32) as usize]=reg_get(&regs,depth,a+1);
 reg_set(&mut regs,depth,a,ex);frame_pc[depth]=pc as u32;continue 'vm;
}

}
if hash==3341295478 {
 if argc!=0 {raise_arity!(argc,0,0);}
 #[cfg(op_enum_external)] if let Some(slot)=(1..enum_contexts.len()).find(|&i|enum_contexts[i].owner==recv){
 let mut ancestor=enum_current;loop {if ancestor==slot{let msg=arena_put_lit(b"Enumerator already running",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(103,msg,297);}if ancestor==0{break;}ancestor=enum_contexts[ancestor].parent;}
 enum_contexts[slot]=EMPTY_ENUM_CONTEXT;}
 reg_set(&mut regs,depth,a,V_NIL);frame_pc[depth]=pc as u32;continue 'vm;
}
if hash==171406884 && exc_class(recv)==121 {
 if argc!=0 {raise_arity!(argc,0,0);}
 let result=exception_args[((native_id(recv)-N_MESSAGE_BASE)%32) as usize];reg_set(&mut regs,depth,a,result);frame_pc[depth]=pc as u32;continue 'vm;
}
#[cfg(op_enum_auto)] {
let no_override=receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none();
let to_enum=hash==3162168620||hash==735793880;
let selected_return=match hash {
#[cfg(op_enum_return_343580968)] 343580968=>true,
#[cfg(op_enum_return_2004231809)] 2004231809=>true,
#[cfg(op_enum_return_1567157941)] 1567157941=>true,
#[cfg(op_enum_return_3751997361)] 3751997361=>true,
#[cfg(op_enum_return_2399039025)] 2399039025=>true,
#[cfg(op_enum_return_2614720443)] 2614720443=>true,
#[cfg(op_enum_return_2642354096)] 2642354096=>true,
#[cfg(op_enum_return_713507632)] 713507632=>true,
#[cfg(op_enum_return_3438994214)] 3438994214=>true,
#[cfg(op_enum_return_297952813)] 297952813=>true,
#[cfg(op_enum_return_3015168490)] 3015168490=>true,
#[cfg(op_enum_return_3353438327)] 3353438327=>true,
#[cfg(op_enum_return_17212644)] 17212644=>true,
#[cfg(op_enum_return_4258742114)] 4258742114=>true,
#[cfg(op_enum_return_2234829510)] 2234829510=>true,
#[cfg(op_enum_return_2568710565)] 2568710565=>true,
#[cfg(op_enum_return_2039784828)] 2039784828=>true,
#[cfg(op_enum_return_2953206010)] 2953206010=>true,
#[cfg(op_enum_return_3723446379)] 3723446379=>true,
_=>false};
let automatic=selected_return && passed_block==V_NIL && (
 (is_array(recv)&&matches!(hash,343580968|3751997361|2399039025|2614720443|2642354096|713507632|3438994214|3015168490|297952813|3353438327|17212644|4258742114|2234829510|2568710565)) ||
 (is_int(recv)&&hash==H_TIMES) || (is_range(recv)&&hash==H_EACH) ||
 (is_hash(recv)&&matches!(hash,343580968|2004231809|2039784828|2953206010|297952813|3353438327|17212644|4258742114|2234829510|2568710565)) || hash==H_LOOP);
if no_override&&(to_enum||automatic){
 let mut args=[V_NIL;MAX_REGS];let offset=if to_enum{0}else{1};
 if argc+offset>=MAX_REGS {return ERR_BASE+141;} if offset==1{args[0]=v_symbol(hash);}
 for i in 0..argc {args[offset+i]=if packed_args{array_index(reg_get(&regs,depth,a+1),i as i64,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1+i)};}
 let index=enumerator_helper(2588925151).unwrap();let m=Method{irep:(ni-ITER_IREPS.len()+core_index(index)) as IrepId,..EMPTY_METHOD};
 invoke_ruby!(m,recv,&args[..argc+offset],a,pc);
}
}
}
