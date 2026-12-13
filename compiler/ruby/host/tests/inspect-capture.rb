require_relative '../../capture/project_capture'
require_relative '../lowering'
require_relative '../regexp-core'
require_relative '../../capture/preparation'
require_relative '../../capture/generator_preparation'
require 'tmpdir'
entry=File.expand_path(ARGV[0])
Dir.mktmpdir do |dir|
 wrapper=File.join(dir,'entry.rb');File.write(wrapper,"require #{entry.inspect}\n")
 [entry,wrapper].each do |path|
  captured=ChiburuPrototype::RubyIR::ProjectCapture.new.capture(path)
  program=captured['program']
  prepared=ChiburuPrototype::RubyIR::Preparation.apply(program,app_rite:captured['rite'])
  generated=ChiburuPrototype::RubyIR::GeneratorPreparation.apply(prepared,core_semantic_upgraded:true).program
  [program,prepared,generated].each do |p|
   parents=p.snapshot['ireps'].flat_map{|r|r['children']};missing=p.snapshot['ireps'].select{|r|r['id']!=0&&!parents.include?(r['id'])}
   puts JSON.generate(path:path,ireps:p.snapshot['ireps'].length,missing:missing.map{|r|r.slice('id','source','name','children')})
  end
 end
end
