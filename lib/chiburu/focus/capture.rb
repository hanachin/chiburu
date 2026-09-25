# frozen_string_literal: true
require_relative 'validate'
module Chiburu
  class FocusBuild
    CAPTURE_STATELESS_FEATURES = %w[
      op_array_and op_array_or op_break op_instance_exec op_integer_chr op_jmpuw op_loadi16
      op_string_casecmp op_string_decimal op_string_dump op_string_nextchar
      op_string_scan_expand op_string_scan_find op_string_scan_index op_string_scan_line
      op_string_scan_mode op_string_scan_piece op_string_scan_rindex op_string_scan_width
      op_string_swapcase op_string_to_i
    ].freeze

    def self.unsupported_capture_features(flags, standard, safe_extra)
      (flags - standard - safe_extra - CAPTURE_STATELESS_FEATURES).reject { |flag| /\Achiburu_core_\d+\z/.match?(flag) }
    end

    def capture(root, work, bytecode, native_compiler: nil)
build=File.join(work,'capture')
FileUtils.mkdir_p(build)
runtime=File.join(build,'runtime');cached_capture=File.read(File.join(runtime,'src/lib.rs')) if File.file?(File.join(runtime,'src/lib.rs'));FileUtils.rm_rf(runtime);FileUtils.mkdir_p(runtime)
%w[src core].each{|n|FileUtils.cp_r(File.join(root,'runtime',n),runtime)}
bytes=File.binread(bytecode)
flags=Chiburu::Features.new(bytes,real_host:true).configuration(File.join(root,'runtime'),host_bridge:true,real_host:true,error_details:true)
standard=JSON.parse(File.read(File.join(__dir__,'capture-layout.json')))
# The serializer below is deliberately limited to this feature layout.
safe_extra=%w[chiburu_core_2 chiburu_core_219 chiburu_core_222 chiburu_core_41 chiburu_core_42 op_class_vars op_exception_backtrace op_exception_details op_globals op_kernel_blocks op_module_include_query op_native_class_copy op_oclass op_regexp_backref chiburu_core_80 chiburu_core_223 chiburu_core_224 chiburu_core_225 chiburu_core_226 chiburu_core_227 op_array_set op_array_and op_array_or op_array_uniq_bang op_array_index_range op_array_index_float op_range_to_s op_kernel_parse_integer op_kernel_parse_float op_kernel_fail op_kernel_method_name op_kernel_callee_name]
safe_extra.concat(%w[chiburu_core_55 op_loadi16]) # Hash#merge Ruby body and an immediate load; no added snapshot state.
unsupported=self.class.unsupported_capture_features(flags,standard,safe_extra)
raise Unsupported, "unsupported features: #{unsupported}" unless unsupported.empty?
flags=(standard+flags).uniq.sort
source=File.read(File.join(runtime,'src/lib.rs'))
schemas={
 1=>['methods','Method',%w[body hash irep class attr_ivar origin_hash origin_class]],
 2=>['user_classes','UserClass',%w[attached attached_valid root_mixins hash namespace native_base parent is_module include_count prepend_count includes[0] includes[1] includes[2] includes[3] prepends[0] prepends[1] prepends[2] prepends[3]]],
 3=>['user_objects','UserObject',%w[class]],
 4=>['constants','ConstantEntry',%w[scope hash value]],
 10=>['array_objs','ArrayObj',%w[start len cap]],
 12=>['ivars','IvarEntry',%w[obj hash value]],
 14=>['hash_objs','HashObj',%w[start len]]
}
counts={1=>'method_count',2=>'user_class_count',3=>'user_object_count',4=>'constant_count',10=>'array_obj_count',12=>'ivar_count',14=>'hash_obj_count'}
scalar=%w[callee pc recv argc a frame_target[depth] method_origin_class(mm) method_origin_hash(mm) class_key 0u64]
hook=<<~RUST
 if hash==718098122 && is_user_class(recv) && user_classes[user_class_index(recv)].hash==SNAP_CHIBURU_HASH {
  if depth!=0 || argc!=0 || arg_offset!=0 || packed_args || kw_raw!=0 || passed_block!=V_NIL ||
     float_count!=0 || range_count!=0 || exception_count!=0 || pending_exc!=V_NIL || pending_unwind {
    return ERR_BASE+300;
  }
  unsafe {
   if user_classes[user_class_index(recv)].namespace!=0 {return ERR_BASE+300;}
RUST
# Avoid hardcoded method hashes in emitted code.
fnv=->(s){s.bytes.reduce(2166136261){|h,b|((h^b)*16777619)&0xffffffff}}
hook=hook.sub('718098122',fnv.call('focus').to_s).sub('SNAP_CHIBURU_HASH',fnv.call('Chiburu').to_s)
checks=%w[depth argc arg_offset packed_args kw_raw passed_block arena_used_now array_obj_count array_elem_used hash_obj_count hash_elem_used env_count float_count range_count ivar_count exception_count pending_exc pending_unwind STRING_COUNT]
diag=checks.each_with_index.map{|expr,i|"neck_field(9,0,#{i},#{expr} as u64);"}.join("\n")
hook=hook.sub('if depth!=0',"unsafe {#{diag}}\n if depth!=0")
# These additional layouts are allowed only when their uncaptured state is empty.
hook << <<~RUST
 #[cfg(any(op_array_freeze,op_array_frozen))] if ARRAY_FROZEN[..array_obj_count].iter().any(|v|*v) {return ERR_BASE+300;}
 #[cfg(op_collection_subclass)] if COLLECTION_ARRAY_CLASS[..array_obj_count].iter().any(|v|*v!=0) {return ERR_BASE+300;}
 #[cfg(op_native_class_copy)] if COLLECTION_STRING_CLASS[..STRING_COUNT].iter().any(|v|*v!=0) {return ERR_BASE+300;}
 #[cfg(op_globals)] if global_count!=0 {return ERR_BASE+300;}
 #[cfg(op_class_vars)] if user_classes[..user_class_count].iter().any(|c|c.frozen) || user_objects[..user_object_count].iter().any(|o|o.frozen) {return ERR_BASE+300;}
 #[cfg(op_native_class_copy)] if user_classes[..user_class_count].iter().any(|c|c.copied_native) {return ERR_BASE+300;}
 #[cfg(op_regexp_backref)] if backref_frames[0]!=V_NIL {return ERR_BASE+300;}
 #[cfg(op_exception_details)] if next_exception_name!=V_NIL || next_exception_args!=V_NIL {return ERR_BASE+300;}
RUST
hook<<"for j in 0..array_elem_used {neck_field(11,j as u32,0,array_elems[j]);}\n"
hook<<"for j in 0..hash_elem_used {neck_field(15,j as u32,0,hash_elems[j]);}\n"
hook<<"for j in 0..env_count {neck_field(16,j as u32,0,env_parent[j] as u64);\n"
hook<<"#[cfg(op_kernel_blocks)] neck_field(16,j as u32,1,env_block_query[j] as u64);\n"
hook<<"#[cfg(op_method_visibility_state)] {neck_field(16,j as u32,2,env_visibility[j] as u64);neck_field(16,j as u32,3,env_target[j]);}\n"
hook<<"#[cfg(op_regexp_backref)] {neck_field(16,j as u32,4,backref_roots[j] as u64);neck_field(16,j as u32,5,backref_values[j]);}\n"
hook<<"for r in 0..MAX_REGS {neck_field(17,j as u32,r as u32,env_values[j*MAX_REGS+r]);}}\n"
scalar.each_with_index{|s,k|hook<<"neck_field(0,0,#{k},#{s} as u64);\n"}
schemas.each do |kind,(array,type,fields)|
 hook<<"for j in 0..#{counts.fetch(kind)} { let item=#{array}[j];\n"
 fields.each_with_index{|f,k|hook<<"neck_field(#{kind},j as u32,#{k},item.#{f} as u64);\n"}
 hook<<"}\n"
end
hook<<"for j in 0..STRING_COUNT { neck_field(7,j as u32,0,STRING_OBJECTS[j]);neck_field(7,j as u32,1,STRING_FROZEN[j] as u64); }\n"
hook<<"for j in 0..arena_used_now {neck_field(13,j as u32,0,*arena_ptr().add(j) as u64);}\n"
hook<<"for j in 0..ni {neck_field(5,j as u32,0,irep_scopes[j] as u64);}\n"
hook<<"for j in 0..MAX_REGS {neck_field(6,j as u32,0,reg_get(&regs,0,j));}\n"
hook<<"}\nreturn 0;\n}\n"
anchor='let callee=mm.irep as usize;'
raise 'hook changed' unless source.scan(anchor).size==1
capture=source.sub(anchor,anchor+"\n"+hook)
capture+="\n#[link(wasm_import_module=\"neck_diag\")] unsafe extern \"C\" { #[link_name=\"field\"] fn neck_field(kind:u32,index:u32,key:u32,value:u64); }\n" unless native_compiler
if native_compiler
 File.write(File.join(runtime,'src/lib.rs'),capture)
 executable=File.join(build,'capture-native')
 native_compiler.call(File.join(runtime,'src/lib.rs'),flags,bytecode,executable,capture:true)
 state_path=File.join(work,'capture-state.json')
 run_native_capture(executable,bytecode,state_path)
else
command=[ENV.fetch('RUSTC','rustc'),*Chiburu::Tasks.rust_flags,'--extern',"libm=#{root}/.build/libm.rlib"]
compile=lambda do |src,selected,out|
 File.write(File.join(runtime,'src/lib.rs'),src)
 result=nil
 Chiburu::Tasks.with_irep_capacity(bytecode,selected) do |irep_flags|
  result=Open3.capture3(*command,*irep_flags,*selected.flat_map{|f|['--cfg',f]},File.join(runtime,'src/lib.rs'),'-o',out)
 end
 _,err,status=result
 File.write(File.join(build,File.basename(out)+'.log'),err)
 raise "compile failed: #{out}\n#{err[-6000..]||err}" unless status.success?
end
unless ENV['NECK_REUSE_CAPTURE']=='1' && cached_capture==capture && File.file?(File.join(build,'capture.wasm'))
 compile.call(capture,flags,File.join(build,'capture.wasm'))
end
state_path=File.join(work,'capture-state.json')
run_capture(File.join(build,'capture.wasm'),bytecode,state_path)
end
state=JSON.parse(File.read(state_path)).fetch('fields').map{|kind,i,k,v|[kind,i,k,Integer(v)]}
meta=state.select{|kind,*|kind==0}.to_h{|_,i,k,v|[k,v]}
validation=FocusValidation.check(bytes,state)
capture_manifest={input_sha256:Digest::SHA256.hexdigest(bytes),state_sha256:Digest::SHA256.file(state_path).hexdigest,flags:flags,irep_id_width:Chiburu::Tasks.irep_id_width(bytecode,flags),validation:validation}
File.write(File.join(work,'capture-manifest.json'),JSON.pretty_generate(capture_manifest)+"\n")
capture_manifest

    end
  end
end
