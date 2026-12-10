# Diagnostic only: compare complete fresh emitter states from the same Program.
require_relative '../../capture/project_capture'
require_relative '../compiler_entry'
require_relative '../fresh_emitter_state'
capture=ChiburuWIT.capture_rack(File.expand_path(ARGV.fetch(0)))
prepared=ChiburuPrototype::RubyIR::Preparation.apply(capture.fetch('program'),app_rite:capture.fetch('rite'))
result={}
ChiburuPrototype::RubyIR::AnalysisSession.new(prepared).within do
  generators=2.times.map do
    ChiburuPrototype::WasmLowering.lower(prepared,specialize:true,trim:false,reachability:false,retention_mode:'all_saved',full_direct:true,full_retention:'all_saved',core_semantic_upgraded:ENV['CHIBURU_CORE_SEMANTIC_UPGRADE']=='1').generator
  end
  generators.each do |gen|
    operations=ChiburuWIT::OPS.select{|o|o['result']['kind']=='result' && gen.send(:cid,o['class'])>0 && gen.instance_variable_get(:@symbol_ids).key?('__wit_'+o['ruby_name'])}
    gen.instance_variable_set(:@wit_native_codec,ChiburuWIT::NativeCodecIR.new(gen,operations,ChiburuWIT::APPLICATION_CONTRACT))
  end
  witness=ChiburuWIT::FreshEmitterState.new(generators[0])
  result[:state_witness]=witness.verify!(generators[1]).merge(equal:true)
  if ENV['CHECK_AFTER_EMISSION']=='1'
    generators[0].generate
    fresh=ChiburuPrototype::WasmLowering.lower(prepared,specialize:true,trim:false,reachability:false,retention_mode:'all_saved',full_direct:true,full_retention:'all_saved',core_semantic_upgraded:ENV['CHIBURU_CORE_SEMANTIC_UPGRADE']=='1').generator
    ops=ChiburuWIT::OPS.select{|o|o['result']['kind']=='result' && fresh.send(:cid,o['class'])>0 && fresh.instance_variable_get(:@symbol_ids).key?('__wit_'+o['ruby_name'])}
    fresh.instance_variable_set(:@wit_native_codec,ChiburuWIT::NativeCodecIR.new(fresh,ops,ChiburuWIT::APPLICATION_CONTRACT))
    result[:fresh_after_emission]=witness.verify!(fresh).merge(equal:true)
    fields=%i[@snapshot @active_methods @record_data @records @methods @method_table @class_table @restored @symbols @symbol_ids]
    result[:metadata_after_emission]={equal:fields.all?{|name|Marshal.dump(generators[0].instance_variable_get(name))==Marshal.dump(fresh.instance_variable_get(name))}}
    raise 'metadata changed across fresh lowering' unless result[:metadata_after_emission][:equal]
    generators=[generators[1],fresh]
  end
  dumps=generators.map{|g|Marshal.dump(g)}
  result[:whole_generator]={equal:dumps[0]==dumps[1],bytes:dumps.map(&:bytesize),sha256:dumps.map{|v|Digest::SHA256.hexdigest(v)}}
  (generators[0].instance_variables|generators[1].instance_variables).sort.each do |name|
    values=generators.map{|g|g.instance_variable_get(name)}
    begin
      dumps=values.map{|v|Marshal.dump(v)}
      result[name]={classes:values.map{|v|v.class.name},equal:dumps[0]==dumps[1],bytes:dumps.map(&:bytesize),sha256:dumps.map{|v|Digest::SHA256.hexdigest(v)}}
    rescue StandardError=>error
      result[name]={classes:values.map{|v|v.class.name},error:error.message}
    end
  end
end
File.write(ARGV.fetch(1),JSON.pretty_generate(result)+"\n")
puts JSON.generate(fields:result.length,unequal:result.select{|k,v|v[:equal]==false},unsupported:result.select{|k,v|v[:error]})
