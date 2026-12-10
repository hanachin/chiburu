# frozen_string_literal: true
require_relative 'release'
require_relative 'closed_rack_frontier'
module ChiburuWIT
 # Full mapping/closure retention: selection needs no predecessor emission.
 class ConservativeRelease < Release
  def initialize(generator)
   @generator=generator;@snapshot=generator.instance_variable_get(:@snapshot)
   @native_root=File.expand_path('../chiburu',__dir__)
   @native_sources=ChiburuPrototype::NativeRuntimeEdgeAudit.compiler_source_digest(@native_root)
   @sources=source_binding;@implementations=implementation_binding
   reject!('unreviewed runtime semantics') unless ChiburuPrototype::CallableScopeSemanticPins.verify['supported']
   validate_snapshot_roots!
   reject!('saved continuation') if @snapshot.fetch('objects').any? { |o| %w[Frame CallFrame Continuation].include?(o['kind']) }
   objects=@snapshot.fetch('objects').to_h { |o| [o.fetch('id'),o] }
   extra=@snapshot.fetch('native_enum_step_definitions',{}).values+@snapshot.fetch('method_closures',{}).values.map do |row|
    row.is_a?(Hash) ? (row.key?('ref') ? objects.fetch(row['ref']).fetch('irep') : row.fetch('irep')) : row
   end
   @proof=ChiburuPrototype::ExecutionReachabilityProof.new(@snapshot).structural_candidate(additional_roots:extra.uniq)
   reject!('incomplete structural closure') unless @proof['complete']
   @structural_proof=@proof
   @closed_frontier=ClosedRackFrontier.analyze(@snapshot)
   if @closed_frontier['supported']
    reject!('frontier escapes structural retention') unless (@closed_frontier.fetch('retained_ireps')-@proof.fetch('retained_ireps')).empty?
    @proof=@closed_frontier
   end
   keep=@proof.fetch('retained_ireps');all=@snapshot.fetch('ireps').map { |r| r.fetch('id') }.sort
   drop=@proof.fetch('candidate_removed_ireps')
   reject!('invalid body partition') unless (keep&drop).empty? && (keep+drop).sort==all
   reject!('not an ungenerated all-saved emitter') unless generator.module_assembly_ir.nil? && generator.instance_variable_get(:@compiled).keys.sort==all
   @base_methods=(generator.methods+generator.private_methods).uniq.to_h { |n| [n,generator.method(n)] }
   @metadata=metadata
   generator.instance_variable_set(:@active_ids,keep.to_set)
   generator.instance_variable_set(:@active_ireps,@snapshot.fetch('ireps').select { |r| keep.include?(r['id']) })
   generator.instance_variable_set(:@compiled,generator.instance_variable_get(:@compiled).select { |id,_| keep.include?(id) })
   reject!('selection changed metadata') unless metadata==@metadata
   @report={'version'=>'wit-pre-emission-structural-v1','applied'=>false,'deletion_authority'=>false,
    'selection_precision'=>(@closed_frontier.dig('method_closure','supported') ? 'closed Rack data domain with selector closure and required final native verification' : @closed_frontier['supported'] ? 'closed Rack application with source-bound data type domain' : 'all mappings, closures, fixed/enum helpers, children and pending autoloads'),
    'closed_rack_frontier'=>@closed_frontier,'structural_fallback'=>@structural_proof,
    'structural_proof'=>@proof,'root_checks'=>@root_checks,'preselection_generation_count'=>0,'generation_count'=>1,
    'removed_irep_bodies'=>drop,'removed_irep_body_count'=>drop.size}
  end
  def validate_snapshot_roots!
   ids=@snapshot.fetch('ireps').map { |r| r.fetch('id') }.to_set
   valid=->(id){id.is_a?(Integer) && ids.include?(id)}
   objects=@snapshot.fetch('objects');by_id=objects.to_h { |o| [o.fetch('id'),o] }
   methods=objects.filter_map { |o| o['method_value'] if o['method_value'].is_a?(Hash) }
   proxy=->(d){d['irep']==-7 && d['missing_proxy']==true && [true,false].include?(d['bound']) &&
    d['selector'].is_a?(String) && !d['selector'].empty? && @snapshot.fetch('classes').key?(d['owner'])}
   @root_checks={
    'saved_method_shapes'=>objects.all? { |o| !o.key?('method_value') || o['method_value'].is_a?(Hash) },
    'saved_closures'=>objects.select { |o| o['kind']=='Closure' }.all? { |o| valid.call(o['irep']) },
    'saved_methods'=>methods.all? { |d| valid.call(d['irep']) || (d['native_target'].is_a?(String) && !d['native_target'].empty?) || proxy.call(d) },
    'method_closures'=>@snapshot.fetch('method_closures',{}).values.all? { |d| valid.call(d.is_a?(Hash) ? (d['irep'] || by_id.dig(d['ref'],'irep')) : d) },
    'fixed_helpers'=>@snapshot.fetch('core_fixed_definitions',{}).values.all? { |d| valid.call(d.is_a?(Hash) ? d['id'] : d) },
    'enum_helpers'=>@snapshot.fetch('native_enum_step_definitions',{}).values.all? { |id| valid.call(id) },
    'children'=>@snapshot.fetch('ireps').all? { |r| r.fetch('children',[]).all? { |id| valid.call(id) } },
    'autoloads'=>Array(@snapshot.dig('source_loader','autoloads')).all? { |d| d.is_a?(Hash) && valid.call(@snapshot.dig('source_loader','source_roots',d['path'])) }
   }
   reject!('incomplete saved execution roots') unless @root_checks.values.all?
  end
  def capture_native!(assembly)
   @raw_entry=assembly.exports.fetch('app_call').id
   @raw_entry_semantics=raw_entry_key(assembly,@raw_entry)
   @entry_operand_inventory=entry_operands(assembly)
  end
  def finish!(assembly,operations)
   previous_render_session=Thread.current[IR::AssemblyRenderSession::KEY]
   render_session=IR::AssemblyRenderSession.new
   Thread.current[IR::AssemblyRenderSession::KEY]=render_session
   validate_boundary!(assembly,operations)
   if @closed_frontier['supported']
    ClosedRackFrontier.validate_binding!
    reject!('frontier analysis sources changed') unless ClosedRackFrontier.source_binding==@closed_frontier.fetch('source_sha256')
    reject!('boundary policy changed') unless Digest::SHA256.file(ClosedRackFrontier::POLICY_PATH).hexdigest==@closed_frontier.fetch('policy_sha256')
   end
   final=native_inventory(assembly,retain_emission:true)
   method_native=if @closed_frontier.dig('method_closure','supported')
    ClosedRackMethodClosure.verify_native!(@snapshot,@closed_frontier.fetch('method_closure'),final)
   end
   reject!('new direct execution operands') unless entry_operands(assembly).all? { |key,count| count<=@entry_operand_inventory.fetch(key,0) }
   actual=assembly.definitions.grep(IR::Function).filter_map { |f| /\Avm_aot_(\d+)\z/.match(f.id)&.[](1)&.to_i }.sort
   reject!('wrong emitted bodies') unless actual==@proof.fetch('retained_ireps')
   @report=freeze_report(@report.merge('applied'=>true,'deletion_authority'=>true,
    'metadata_unchanged'=>true,'raw_entry_semantics_unchanged'=>true,
    'native_inventory_after'=>final['coverage'],'method_closure_native'=>method_native,'audit_projection'=>ChiburuPrototype::NativeRuntimeEdgeAuditIR.index_for(@final_emission).projection_stats,
    'verification_rendering'=>render_session.stats.dup,'source_sha256'=>@sources,
    'native_sources_sha256'=>@native_sources,'emitted_wat_sha256'=>Digest::SHA256.hexdigest(@final_emission)))
  ensure
   Thread.current[IR::AssemblyRenderSession::KEY]=previous_render_session
  end
 end
end
