# frozen_string_literal: true
require_relative 'residual'
require_relative 'reachability'
require_relative 'type_context'
require_relative 'type_dce'
module Chiburu
  class FocusBuild
    def specialize(root, work, input, prune: true, compile_wasm: true)
bytes=File.binread(input)
previous=work
manifest=JSON.parse(File.read(File.join(previous,'capture-manifest.json')))
state_path=File.join(previous,'capture-state.json')
raise 'stale capture input' unless Digest::SHA256.hexdigest(bytes)==manifest.fetch('input_sha256')
raise 'stale capture state' unless Digest::SHA256.file(state_path).hexdigest==manifest.fetch('state_sha256')
fields=JSON.parse(File.read(state_path)).fetch('fields')
irep_id_width=manifest.fetch('irep_id_width',8)
reachability=prune ? FocusReachability.run(bytes,fields,File.join(root,'runtime'),irep_id_width:irep_id_width) : {fields:fields,report:{status:'disabled'}}
File.write(File.join(work,'reachability.json'),JSON.pretty_generate(reachability[:report])+"\n")
result=FocusResidual.build(bytes,reachability[:fields],irep_id_width:irep_id_width)
build=File.join(work,'phase2');FileUtils.mkdir_p(build)
state=result.fetch(:fields)
type_context=Chiburu::FocusTypeContext.build(original_bytes:bytes,projection_bytes:result.fetch(:projection),state:state)
rbs_path=File.join(root,'sig/chiburu.rbs')
rbs=File.file?(rbs_path) ? File.binread(rbs_path) : nil
dce=Chiburu::FocusTypeDCE.run(bytes:result.fetch(:bytes),projection:result.fetch(:projection),type_context:type_context,rbs:rbs)
if dce[:applied]
 result=result.merge(bytes:dce.fetch(:bytes),projection:dce.fetch(:projection))
 type_context=Chiburu::FocusTypeContext.build(original_bytes:bytes,projection_bytes:result.fetch(:projection),state:state)
 type_context=type_context.merge(
  used_symbols_only:true,
  extra_symbols:Chiburu::FocusTypeContext.captured_symbol_names(original_bytes:bytes,state:state)
 )
end
residual_path=File.join(build,'residual.mrb');File.binwrite(residual_path,result.fetch(:bytes))
File.binwrite(File.join(build,'analysis.mrb'),result.fetch(:projection))
File.write(File.join(work,'relocation.json'),JSON.pretty_generate(result.reject{|k,v|%i[bytes projection fields].include?(k)})+"\n")
File.write(File.join(work,'state.json'),JSON.pretty_generate(format:2,fields:state)+"\n")
File.write(File.join(work,'type-dce.json'),JSON.pretty_generate(dce.reject{|key,_|%i[bytes projection].include?(key)})+"\n")
analysis=Chiburu::Features.new(result.fetch(:projection),real_host:true,type_context:type_context,rbs:rbs)
# Snapshot fields are dependency roots too: no initialization opcode will now
# request these features on their behalf. Keep aliases and singleton bindings.
roots=FocusSnapshot.dependencies(state,irep_id_width:irep_id_width)
analysis.extra.merge(roots)
flags=analysis.configuration(File.join(root,'runtime'),host_bridge:true,real_host:true,error_details:true)
phase1=manifest.fetch('flags')
raise Unsupported, "new snapshot layout features unsupported: #{flags-phase1}" unless (flags-phase1).empty?

# Unbounded reflective calls need a more conservative metadata-as-roots policy.
dynamic=analysis.rite.calls.select{|c|Chiburu::Rite::NAMED_METHOD_LOOKUPS.include?(c[:method])&&!c[:dynamic_name]}
raise Unsupported, 'unbounded dynamic method lookup unsupported' unless dynamic.empty?
# Keep static snapshot aliases even where the call graph does not name them.
# Native fields are restored by feature, independent of the phase-1 layout.
method_fields=%w[body hash irep class]+[nil,nil,nil]
method_fields[4]='attr_ivar' if flags.include?('op_attr')
method_fields[5]='origin_hash' if flags.include?('op_alias')
method_fields[6]='origin_class' if flags.include?('op_alias')
schemas={1=>['methods','method_count',method_fields],
 2=>['user_classes','user_class_count',%w[attached attached_valid root_mixins hash namespace native_base parent is_module include_count prepend_count includes[0] includes[1] includes[2] includes[3] prepends[0] prepends[1] prepends[2] prepends[3]]],
 3=>['user_objects','user_object_count',%w[class]],4=>['constants','constant_count',%w[scope hash value]],
 10=>['array_objs','array_obj_count',%w[start len cap]],
 12=>['ivars','ivar_count',%w[obj hash value]],14=>['hash_objs','hash_obj_count',%w[start len]]}
restore=+"// Relocated phase-1 fields for the residual RITE.\n"
schemas.each do |kind,(array,count,names)|
 entries=state.select{|k,*|k==kind}.group_by{|k,i,*|i}.sort
 next if kind==10 && entries.empty?
 restore<<"#{count}=#{entries.size};\n"
 entries.each do |i,values|
  values.each do |k,_,f,v|
   field=names[f];next unless field
   value=%w[attached_valid root_mixins].include?(field) ? (v==0 ? 'false' : 'true') : v.to_s
   restore<<"#{array}[#{i}].#{field}=#{value};\n"
  end
 end
end
arena=state.select{|k,*|k==13}.sort_by{|_,i,*|i}
unless arena.empty?
 restore<<"arena_used_now=#{arena.size};\nif !arena_reserve(0,#{arena.size}){return ERR_BASE+272;}\nstatic FOCUS_ARENA:&[u8]=&[#{arena.map(&:last).join(',')}];\nunsafe {core::ptr::copy_nonoverlapping(FOCUS_ARENA.as_ptr(),arena_ptr(),#{arena.size});}\n"
end
elements=state.select{|k,*|k==11}
unless elements.empty?
 restore<<"array_elem_used=#{elements.size};\n"
 elements.each{|_,i,_,v|restore<<"array_elems[#{i}]=#{v};\n"}
end
hash_elements=state.select{|k,*|k==15}
unless hash_elements.empty?
 restore<<"hash_elem_used=#{hash_elements.size};\n"
 hash_elements.each{|_,i,_,v|restore<<"hash_elems[#{i}]=#{v};\n"}
end
environments=state.select{|k,*|k==16}.group_by{|_,i,*|i}.sort
unless environments.empty?
 restore<<"env_count=#{environments.size};\n"
 environments.each do |i,values|
  values.each do |_,_,field,value|
   case field
   when 0 then restore<<"env_parent[#{i}]=#{value};\n"
   when 1 then restore<<"#[cfg(op_kernel_blocks)] {env_block_query[#{i}]=#{value != 0};}\n"
   when 2 then restore<<"#[cfg(op_method_visibility_state)] {env_visibility[#{i}]=#{value};}\n"
   when 3 then restore<<"#[cfg(op_method_visibility_state)] {env_target[#{i}]=#{value};}\n"
   when 4 then restore<<"#[cfg(op_regexp_backref)] {backref_roots[#{i}]=#{value};}\n"
   when 5 then restore<<"#[cfg(op_regexp_backref)] {backref_values[#{i}]=#{value};}\n"
   end
  end
 end
 state.select{|k,*|k==17}.each{|_,i,f,v|restore<<"env_values[#{i}*MAX_REGS+#{f}]=#{v};\n"}
end
state.select{|k,*|k==5}.each{|_,i,_,v|restore<<"irep_scopes[#{i}]=#{v};\n"}
strings=state.select{|k,*|k==7}.group_by{|k,i,*|i}
restore<<"unsafe {STRING_COUNT=#{strings.size};\n"
strings.each{|i,entries|entries.each{|k,_,f,v|restore<<(f==0 ? "STRING_OBJECTS[#{i}]=#{v};\n" : "STRING_FROZEN[#{i}]=#{v==0 ? 'false' : 'true'};\n")}}
restore<<"}\n"
meta=state.select{|k,*|k==0}.to_h{|k,i,f,v|[f,v]}
state.select{|k,*|k==6}.each{|_,i,_,v|restore<<"reg_set(&mut regs,0,#{i},#{v});\n"}
restore<<"frame_pc[0]=0;depth=0;\n"
runtime=File.join(build,'runtime');FileUtils.rm_rf(runtime);FileUtils.mkdir_p(runtime)
%w[src core].each{|n|FileUtils.cp_r(File.join(root,'runtime',n),runtime)}
source=File.read(File.join(runtime,'src/lib.rs'))
hash64=result[:bytes].bytes.reduce(14695981039346656037){|h,b|((h^b)*1099511628211)&0xffffffffffffffff}
host_hash=->(name){name.bytes.reduce(2166136261){|h,b|((h^b)*16777619)&0xffffffff}}
host=host_hash.call('Host');read=host_hash.call('read');write=host_hash.call('write');delete=host_hash.call('delete')
guard="if len!=#{result[:bytes].bytesize} {return ERR_BASE+301;} let mut snapshot_hash=14695981039346656037u64;for j in 0..len {snapshot_hash=(snapshot_hash^byte(j) as u64).wrapping_mul(1099511628211);}if snapshot_hash!=#{hash64} {return ERR_BASE+301;}\n"
guard<<"unsafe {let owner=singleton_key_from_index(0);if HOST_CLASS_COUNT!=1||HOST_CLASSES[0].hash!=#{host}||HOST_METHOD_COUNT!=3||HOST_METHODS[0].owner!=owner||HOST_METHODS[0].hash!=#{read}||HOST_METHODS[0].callback!=1||HOST_METHODS[1].owner!=owner||HOST_METHODS[1].hash!=#{write}||HOST_METHODS[1].callback!=2||HOST_METHODS[2].owner!=owner||HOST_METHODS[2].hash!=#{delete}||HOST_METHODS[2].callback!=3{return ERR_BASE+301;}}\n"
raise 'restore anchor changed' unless source.scan("    'vm: loop {").size==1 && source.scan('let len=len as usize;').size==1
source=source.sub("    'vm: loop {",restore+"\n    'vm: loop {").sub('let len=len as usize;','let len=len as usize;'+guard)
File.write(File.join(runtime,'src/lib.rs'),source)
File.write(File.join(work,'restore.rs.txt'),restore)
report={irep_id_width:irep_id_width,type_context:{entry_registers:type_context.fetch(:entry_types).fetch(0,{}).transform_values(&:to_s),call_targets:type_context.fetch(:call_targets).transform_keys{|(owner,name)|"#{owner}##{name}"}},type_dce:dce.reject{|key,_|%i[bytes projection].include?(key)},reachability:reachability[:report],phase1_input_sha256:manifest['input_sha256'],residual_sha256:Digest::SHA256.hexdigest(result[:bytes]),analysis_sha256:Digest::SHA256.hexdigest(result[:projection]),snapshot_roots:roots,phase1_flags:phase1,phase2_flags:flags,dropped_flags:phase1-flags,original_rite_bytes:bytes.bytesize,residual_rite_bytes:result[:bytes].bytesize,original_records:result[:original_count],residual_records:result[:retained_count]+1,builds:[]}
# Measure residual RITE under both old and freshly selected features. This
# separates bytecode relocation from the second-pass selection effect.
(compile_wasm ? [['phase2',flags]] : []).each do |label,selected|
 wasm=File.join(build,label+'.wasm')
 result_compile=nil
 Chiburu::Tasks.with_irep_capacity(residual_path,selected,minimum_width:irep_id_width) do |irep_flags|
  result_compile=Open3.capture3(ENV.fetch('RUSTC','rustc'),*Chiburu::Tasks.rust_flags,'--extern',"libm=#{root}/.build/libm.rlib",*irep_flags,*selected.flat_map{|f|['--cfg',f]},File.join(runtime,'src/lib.rs'),'-o',wasm)
 end
 _,err,status=result_compile
 File.write(File.join(build,label+'.log'),err)
 raise "compile failed #{label}: #{err[-5000..]||err}" unless status.success?
 report[:builds]<<{name:label,wasm_bytes:File.size(wasm),total_bytes:File.size(wasm)+result[:bytes].bytesize}
end
File.write(File.join(work,'results.json'),JSON.pretty_generate(report)+"\n")
report.merge(wasm_path:compile_wasm ? File.join(build,'phase2.wasm') : nil,rite_path:residual_path,runtime_path:File.join(runtime,'src/lib.rs'))

    end
  end
end
