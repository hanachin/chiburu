require_relative '../lowering'
require_relative '../../chiburu/lib/backref_ir'
IR=ChiburuWIT::IR
w=ChiburuWIT::WireIR
original=IR::AssemblyField.new(:shared,IR::Backref.new('vm_backref_record',symbols:IR::Backref::SYMBOLS.each_with_index.to_h,match_data_class:1,type_error_class:2))
base=[IR::AssemblyField.new(:memory,IR::Memory.new(id:'linear_memory',minimum:64,maximum:64),exports:['memory']),
 IR::AssemblyField.new(:global,IR::Global.new(id:'heap',type: :i32,mutable:true,value:1024)),
 IR::AssemblyField.new(:global,IR::Global.new(id:'vm_backref_frames',type: :i32,mutable:true,value:0),exports:['head']),
 w.function('alloc',[['size','i32']],['i32'],[['p','i32']],[w.set('p',w.n(:global_get,'heap')),w.n(:global_set,'heap',children:[w.n(:i32_add,children:[w.get('p'),w.get('size')])]),w.get('p')]),
 original,
 w.function('lookup',[['frame','i32']],['i32'],[],[w.call('vm_backref_record',w.get('frame'))],['lookup'])]
%w[old indexed].each do |kind|
 fields=kind=='old' ? base : ChiburuWIT::BackrefIndex.apply(base)
 File.write(ARGV.fetch(0)+'-'+kind+'.wat',IR::AssemblyWatWriter.new.write(IR::Assembly.new(fields)))
end
