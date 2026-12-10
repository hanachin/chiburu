# frozen_string_literal: true
require_relative '../host/compiler_entry'
require_relative '../host/ruby_branch_demand'
prepared, core, output = ARGV
raise 'usage: dump.rb PREPARED CORE OUTPUT' unless output
C=ChiburuPrototype
program=C::RubyIR::Program.new(JSON.parse(File.read(prepared)).fetch('snapshot'))
store=C::RubyIR::CoreBuildArtifact::Store.new(JSON.parse(File.read(core)),mrbc:ENV.fetch('MRBC'))
reasons={}
snapshot=nil
proof=C::RubyIR::CoreBuildArtifact.within(store) do
  C::AuditAnalysisCache.new.within do
    C::RubyIR::AnalysisSession.new(program).within do
      # Match compile_program's actual pre-emission snapshot, including the
      # core method mappings and native enum lookup markers added by lowering.
      generator=C::WasmLowering.lower(program,specialize:true,trim:false,reachability:false,
        retention_mode:'all_saved',full_direct:true,full_retention:'all_saved',
        core_semantic_upgraded:ENV['CHIBURU_CORE_SEMANTIC_UPGRADE']=='1').generator
      snapshot=generator.instance_variable_get(:@snapshot)
      ChiburuWIT::ClosedRackFrontier.analyze(snapshot,reason_dump:reasons)
    end
  end
end
raise proof['reason'].to_s unless proof['supported'] && proof.dig('method_closure','supported')
selected=proof.fetch('method_closure').fetch('retained_ireps')
report=ChiburuWIT::RubyBranchDemand.scoped(snapshot).prepare_contexts(snapshot).report(selected)
report['snapshot_sha256']=proof.fetch('snapshot_sha256')
report['prepared_sha256']=Digest::SHA256.file(prepared).hexdigest
report['primary_metrics']=['generated_wasm_bytes','retained_irep_bodies']
File.write(output,JSON.pretty_generate(report)+"\n")
puts JSON.generate(report.slice('branch_count','candidate_count'))
