# Diagnostic only. The predecessor HostCodec audit is NOT a WIT certificate.
# Its selector candidates must never authorize deletion in the WIT output.
require 'zlib'
require_relative '../lowering'
require_relative '../../emission/native_runtime_edge_audit_ir'
require_relative '../../chiburu/lib/selector_execution_closure'
snapshot_path, output = ARGV
snapshot = JSON.parse(Zlib::GzipReader.open(snapshot_path, &:read))
program = ChiburuPrototype::RubyIR::Program.new(snapshot)
ChiburuPrototype::RubyIR::AnalysisSession.new(program).within do
  lower = ChiburuPrototype::WasmLowering.lower(program, specialize: true,
    trim: false, reachability: false, retention_mode: 'all_saved',
    full_direct: true, full_retention: 'all_saved')
  generator = lower.generator
  warn 'predecessor native audit'
  audit = ChiburuPrototype::NativeRuntimeEdgeAuditIR.audit_generator(generator,
    entry_contract: 'host_call_json_env')
  warn 'predecessor selector diagnostic'
  result = ChiburuPrototype::SelectorExecutionClosure.new(
    generator.instance_variable_get(:@snapshot), runtime_edge_audit: audit,
    compiler_context: generator).analyze
  result['wit_deletion_authority'] = false
  result['diagnostic_scope'] = 'predecessor boundary only; requires independent WIT entry and transformation proof'
  File.write(output, JSON.pretty_generate(result) + "\n")
  puts JSON.generate(result.slice('complete', 'fallback', 'statistics', 'first_widen'))
end
