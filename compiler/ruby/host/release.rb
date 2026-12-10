# frozen_string_literal: true
require_relative '../emission/native_runtime_edge_audit_ir'
require_relative '../chiburu/lib/selector_execution_closure'
require_relative '../chiburu/lib/execution_reachability_proof'
require_relative '../chiburu/lib/assembly_pruner_ir'
require_relative 'selector_transfer'
require_relative 'fresh_emitter_state'
require_relative '../emission/assembly_body_partition'
module ChiburuWIT
  # Full-mapping structural retention is the fallback. Selector body deletion
  # additionally requires a fresh candidate and a checked WIT boundary transfer.
  class Release
    class Rejected < StandardError; end
    attr_reader :report
    def initialize(generator, selection_backend: :ir)
      @generator=generator
      @fresh_emitter_state=FreshEmitterState.new(generator) if selection_backend==:fresh
      @snapshot=generator.instance_variable_get(:@snapshot)
      @native_root=File.expand_path('../chiburu',__dir__)
      @native_sources=ChiburuPrototype::NativeRuntimeEdgeAudit.compiler_source_digest(@native_root)
      @sources=source_binding
      @implementations=implementation_binding
      @audit=ChiburuPrototype::NativeRuntimeEdgeAuditIR.audit_generator(generator,entry_contract:'host_call_json_env')
      reject!('incomplete predecessor native audit') unless @audit.coverage_complete? && @audit.validate_for_compiler_context(generator:generator,snapshot:@snapshot,emitted_wat:@audit.emitted_wat)
      closure=ChiburuPrototype::SelectorExecutionClosure.new(@snapshot,runtime_edge_audit:@audit,compiler_context:generator)
      @selector_candidate=closure.analyze unless ENV['CHIBURU_WIT_SELECTOR_RELEASE']=='0'
      @selector_report=freeze_report(@selector_candidate) if @selector_candidate
      @roots=closure.send(:native_root_obligation_status,@audit.report.fetch('direct_irep_reentry_obligations'))
      reject!('native root obligations are incomplete') unless @roots['complete']
      objects=@snapshot.fetch('objects').to_h{|o|[o.fetch('id'),o]}
      extra=@snapshot.fetch('native_enum_step_definitions',{}).values + @snapshot.fetch('method_closures',{}).values.map do |row|
        row.is_a?(Hash) ? (row.key?('ref') ? objects.fetch(row['ref']).fetch('irep') : row.fetch('irep')) : row
      end
      @proof=ChiburuPrototype::ExecutionReachabilityProof.new(@snapshot).structural_candidate(additional_roots:extra.uniq)
      reject!('incomplete structural closure') unless @proof['complete']
      @base_methods=(generator.methods+generator.private_methods).uniq.to_h{|name|[name,generator.method(name)]}
      @raw_entry=generator.module_assembly_ir.exports.fetch('app_call').id
      @raw_entry_semantics=raw_entry_key(generator.module_assembly_ir,@raw_entry)
      @entry_operand_inventory=entry_operands(generator.module_assembly_ir)
      @proof=IR.freeze_copy(@proof)
      @roots=IR.freeze_copy(@roots)
      @metadata=metadata
      @report={'version'=>'wit-all-mapping-body-release-v1','applied'=>false,'deletion_authority'=>false,
        'selection_precision'=>'all_mappings_all_pending_structural_closure',
        'input_type_refinement_used'=>false,'method_mapping_removal'=>false,
        'method_implementation_root_omission'=>false,'roots'=>@roots,'structural_proof'=>@proof}
    end
    def native_inventory(assembly, retain_emission: false)
      wat=IR::AssemblyEmission.new(IR::AssemblyWatWriter.new.write(assembly),assembly:assembly)
      @final_emission=wat if retain_emission
      symbols=@generator.instance_variable_get(:@symbol_ids)
      result=ChiburuPrototype::NativeRuntimeEdgeAuditIR.within { ChiburuPrototype::NativeRuntimeEdgeAudit::Analyzer.new(wat,symbols).analyze }
      reject!('unclassified WIT native edge') unless result.dig('coverage','native_runtime_edge_coverage_complete') && result.fetch('unsupported_call_syntax_sites').empty? && result.fetch('native_indirect_edges').empty? && result.dig('coverage','unresolved_finite_symbol_id_count')==0
      result
    end
    def validate_boundary!(assembly,operations)
      reject!('exported table or indirect calls') if assembly.definitions.any?{|d|d.is_a?(IR::Table)} || assembly.function_structures.values.any?{|s|s.fetch(:indirect_call)}
      exports=assembly.exports.select{|name,ref|ref.kind==:function}
      reject!('raw Guest entry or constructors exported') unless exports.keys.sort==%w[alloc_input wit_call]
      reject!('raw Guest entry body changed') unless raw_entry_key(assembly,'wit_raw_app')==@raw_entry_semantics
      allowed=OPS.to_h{|op|[[op['module'],op['name']],op]}
      assembly.definitions.grep(IR::Function).select(&:import).each do |f|
        op=allowed[f.import];reject!('unrecognized Host import') unless op
        expected=op['result']['kind']=='result' ? [%i[i32 i32],%i[i32 i32 i32]] : [op['params'].values.map{|t|SCALARS.fetch(t['kind'])},[SCALARS.fetch(op['result']['kind'])]]
        reject!('Host import signature changed') unless [f.params,f.results]==expected
      end
      reject!('WIT emitter implementation changed') unless @generator.method(:builtins_ir).owner==Builtins && @generator.method(:string_split_regexp_runtime_wat).owner==RegexpRuntime
      reject!('snapshot or method metadata changed') unless metadata==@metadata
      reject!('proof sources changed') unless source_binding==@sources && implementation_binding==@implementations
      reject!('native sources changed') unless ChiburuPrototype::NativeRuntimeEdgeAudit.compiler_source_digest(@native_root)==@native_sources
      @base_methods.each do |name,expected|
        current=@generator.method(name)
        current=current.super_method while current && [Builtins,RegexpRuntime].include?(current.owner)
        reject!('native emitter method changed: '+name.to_s) unless current && current.unbind==expected.unbind
      end
    end
    def apply!(assembly,operations)
      validate_boundary!(assembly,operations)
      @wit_before=native_inventory(assembly)
      @wit_operands=entry_operands(assembly)
      reject!('WIT changed direct reentry operands') unless @wit_operands.all?{|key,count|count<=@entry_operand_inventory.fetch(key,0)}
      # Every newly introduced selector call remains inside the independently
      # rooted full mapping catalog. No new direct IREP reentry site is allowed.
      before=direct_reentry_inventory(@audit.report)
      after=direct_reentry_inventory(@wit_before)
      reject!('WIT introduced direct IREP reentry') unless after.all?{|key,count|count<=before.fetch(key,0)}
      if @selector_candidate
        begin
          transfer=SelectorTransfer.new(@selector_candidate,@audit.report,@wit_before,assembly)
          @proof=@selector_report
          @report.merge!('version'=>'wit-selector-body-release-v2','selection_precision'=>'source_bound_selector_closure',
            'selector_transfer'=>transfer.report,'selector_proof'=>@proof)
          warn JSON.generate(phase:'selector_transfer',state:'accepted',retained:@proof['retained_ireps'].length,removed:@proof['candidate_removed_ireps'].length) if ENV['CHIBURU_BUILD_PROGRESS']=='1'
          if @proof.fetch('widen_events').empty? && @proof.fetch('barriers').empty?
            names=@proof.fetch('dispatch_edges').map{|r|r['selector']}.compact
            names+=@audit.report.fetch('native_edges').select{|r|r['selector_role']=='ruby_dispatch'}.flat_map{|r|Array(r['selector_superset_names'])}
            names+=@snapshot.fetch('ireps').select{|r|@proof['retained_ireps'].include?(r['id'])}.flat_map{|r|r.fetch('symbols')}
            names+=@snapshot.fetch('method_native_aliases',{}).values.map{|r|r['name']}
            symbols=@generator.instance_variable_get(:@symbol_ids)
            @generator.instance_variable_set(:@wit_native_domain,names.filter_map{|name|symbols[name]}.uniq.sort)
            @report['native_selector_domain']=names.uniq.sort
          end
        rescue SelectorTransfer::Rejected => error
          @report['selector_transfer']={'complete'=>false,'fallback'=>'all_mapping_structural','reason'=>error.message}
          @report['selector_candidate_diagnostic']=@selector_report
          warn JSON.generate(phase:'selector_transfer',state:'fallback',reason:error.message) if ENV['CHIBURU_BUILD_PROGRESS']=='1'
        end
      end
      all=@snapshot.fetch('ireps').map{|r|r.fetch('id')}.sort
      keep=@proof.fetch('retained_ireps');drop=@proof.fetch('candidate_removed_ireps')
      reject!('invalid executable partition') unless keep==keep.uniq.sort && drop==drop.uniq.sort && (keep&drop).empty? && (keep+drop).sort==all
      reject!('generator is not all_saved') unless @generator.instance_variable_get(:@active_ids).to_a.sort==all && @generator.instance_variable_get(:@compiled).keys.sort==all
      @generator.instance_variable_set(:@active_ids,keep.to_set)
      @generator.instance_variable_set(:@active_ireps,@snapshot.fetch('ireps').select{|r|keep.include?(r.fetch('id'))})
      @generator.instance_variable_set(:@compiled,@generator.instance_variable_get(:@compiled).select{|id,_|keep.include?(id)})
      @report.merge!('removed_irep_bodies'=>drop,'retained_irep_bodies'=>keep,'removed_irep_body_count'=>drop.length)
    end
    def select_assembly(assembly)
      @partition=IR::AssemblyBodyPartition.apply(assembly,
        all_ids:@snapshot.fetch('ireps').map{|row|row.fetch('id')}.sort,
        keep_ids:@proof.fetch('retained_ireps'))
      @report['ir_body_partition']=@partition.report
      @partition.assembly
    end
    def validate_partition_output!(assembly)
      expected=@partition.assembly
      dispatcher=assembly.fields.select{|field|field.style==:dispatch}
      original=expected.fields.find{|field|field.style==:dispatch}
      reject!('partition dispatcher changed') unless dispatcher.length==1 && dispatcher.first.value.targets==original.value.targets &&
        IR::FunctionSemantics.key(dispatcher.first.definition)==IR::FunctionSemantics.key(original.definition)
      data=->(value){value.fields.reject{|field|field.definition.is_a?(IR::Function)}}
      reject!('partition changed retained data') unless data.call(assembly)==data.call(expected)
      bodies=->(value){value.fields.select{|field|field.definition.is_a?(IR::Function) && /\Avm_aot_\d+\z/.match?(field.definition.id)}.to_h{|field|[field.definition.id,field]}}
      before=bodies.call(expected);after=bodies.call(assembly)
      reject!('partition body inventory changed') unless before.keys.sort==after.keys.sort
      reject!('retained body changed') unless before.all?{|id,field|after.fetch(id).equal?(field)}
    end
    def rebind_fresh!(fresh)
      receipt=@fresh_emitter_state.verify!(fresh)
      reject!('fresh emitter metadata differs') unless metadata_for(fresh)==@metadata
      all=@snapshot.fetch('ireps').map{|row|row.fetch('id')}.sort
      reject!('fresh emitter is not all_saved') unless fresh.instance_variable_get(:@active_ids).to_a.sort==all && fresh.instance_variable_get(:@compiled).keys.sort==all
      keep=@proof.fetch('retained_ireps')
      fresh.instance_variable_set(:@active_ids,keep.to_set)
      fresh.instance_variable_set(:@active_ireps,fresh.instance_variable_get(:@snapshot).fetch('ireps').select{|row|keep.include?(row.fetch('id'))})
      fresh.instance_variable_set(:@compiled,fresh.instance_variable_get(:@compiled).select{|id,_|keep.include?(id)})
      fresh.instance_variable_set(:@wit_native_domain,@generator.instance_variable_get(:@wit_native_domain))
      fresh.extend(Builtins);fresh.extend(RegexpRuntime)
      @generator=fresh
      @report['fresh_emitter']=receipt.merge('metadata_identical'=>true)
      fresh
    end
    def finish!(assembly,operations)
      validate_boundary!(assembly,operations)
      final=native_inventory(assembly,retain_emission:true)
      if @report.dig('selector_transfer','complete')
        @report['final_selector_transfer']=SelectorTransfer.new(@selector_candidate,@audit.report,final,assembly).report
      end
      reject!('selection changed direct reentry operands') unless entry_operands(assembly).all?{|key,count|count<=@wit_operands.fetch(key,0)}
      before=direct_reentry_inventory(@wit_before)
      reject!('selection introduced direct reentry') unless direct_reentry_inventory(final).all?{|key,count|count<=before.fetch(key,0)}
      actual=assembly.definitions.grep(IR::Function).filter_map{|f|/\Avm_aot_(\d+)\z/.match(f.id)&.[](1)&.to_i}.sort
      if @partition
        validate_partition_output!(assembly)
        expected=@partition.report.fetch('physical_retained').map{|id|Integer(id.delete_prefix('vm_aot_'),10)}.sort
      else
        expected=@proof.fetch('retained_ireps')
      end
      reject!('selected executable inventory differs') unless actual==expected
      bytes=final_emission(assembly)
      @report.merge!('applied'=>true,'deletion_authority'=>true,'metadata_unchanged'=>true,
        'raw_entry_semantics_unchanged'=>true,
        'typed_entry_no_callable_injection'=>true,'native_inventory_before'=>@wit_before['coverage'],
        'native_inventory_after'=>final['coverage'],'source_sha256'=>@sources,'native_sources_sha256'=>@native_sources,
        'emitted_wat_sha256'=>Digest::SHA256.hexdigest(bytes),'predecessor_proof_used_for'=>(@report['selector_transfer']&.fetch('complete',false) ? 'fresh selector overapproximation with independent WIT boundary transfer; root argument TOP' : 'unchanged native reentry/root provenance only; no predecessor input-type refinement'))
      @report=freeze_report(@report)
    end
    # Reuse only this exact immutable Assembly's already checked output.
    # This does not cache scanner authorization or bypass boundary validation.
    def final_emission(assembly)
      reject!('no matching final emission') unless @final_emission && @final_emission.checked_assembly.equal?(assembly)
      @final_emission
    end
    # Reports include timing Floats and immutable nominal type values, unlike
    # executable IR metadata. Copy only this explicit report value vocabulary.
    # Selection authorization still uses the fresh, original analyzer result.
    def freeze_report(value)
      case value
      when ChiburuPrototype::InstanceType then freeze_report(value.to_h)
      when Hash then value.to_h{|key,item|[freeze_report(key),freeze_report(item)]}.freeze
      when Array then value.map{|item|freeze_report(item)}.freeze
      when String then value.dup.freeze
      when Integer,Symbol,NilClass,TrueClass,FalseClass then value
      when Float
        reject!('non-finite report number') unless value.finite?
        value
      else reject!('unsupported report object: '+value.class.name)
      end
    end
    def direct_reentry_inventory(report)
      report.fetch('native_edges').select{|r|r['classification']=='direct_irep_reentry'}.each_with_object(Hash.new(0)){|r,h|h[[r['owner'],r['callee'],r['subtype']]]+=1}
    end
    def raw_entry_key(assembly,id)
      function=assembly.definitions.grep(IR::Function).find{|f|f.id==id}
      reject!('raw Guest entry missing') unless function && !function.import
      IR::FunctionSemantics.key(function)
    end
    def entry_operands(assembly)
      targets=%w[vm_exec vm_resume vm_object_call_closure vm_object_exec_method vm_object_exec_body vm_object_hook]
      reader=IR::AssemblyPruner.new(functions:[])
      result=Hash.new(0)
      assembly.fields.each do |field|
        f=field.definition;next unless f.is_a?(IR::Function)
        owner=f.id=='wit_raw_app' ? @raw_entry : f.id
        expected=Hash.new(0);seen=Hash.new(0)
        f.each_instruction do |instruction|
          op=instruction.op
          next unless op==:call || op==:return_call
          instruction.arguments.each{|ref|expected[ref.id]+=1 if IR::Ref===ref && ref.kind==:function && targets.include?(ref.id)}
        end
        # The final native inventory independently authenticates every field
        # against its definition. No execution operand can hide in a field
        # with an empty typed target census after that gate succeeds.
        next if expected.empty?
        reader.visit(reader.source_nodes(field)) do |node|
          next unless %w[call return_call].include?(node['op']) && targets.include?(node['arguments'].first)
          result[[owner,JSON.generate(node)]]+=1
          seen[node['arguments'].first]+=1
        end
        reject!('incomplete typed operand inventory: '+f.id) unless seen==expected
      end
      result
    end
    def implementation_binding
      modules={Builtins=>'lowering.rb',RegexpRuntime=>'regexp-runtime.rb',RegexpLiteralSite=>'regexp-runtime.rb',WireIR=>'wire_ir.rb',BackrefIndex=>'backref_index.rb',PackGuard=>'pack_guard.rb',NativeClosure=>'native_closure.rb',NativeCodecIR=>'native_codec_ir.rb',SelectorTransfer=>'selector_transfer.rb',FreshEmitterState=>'fresh_emitter_state.rb',IR::AssemblyBodyPartition=>'../emission/assembly_body_partition.rb'}
      modules.merge!({NativeFieldDemand=>'native_field_demand.rb',NativeFieldDemand::Session=>'native_field_demand.rb',
        NativeFieldDemand::FieldFactory=>'native_field_demand.rb',NativeFieldDemand::Assemblies=>'native_field_demand.rb'})
      modules.flat_map do |mod,file|
        methods=(mod.instance_methods(false)+mod.private_instance_methods(false)).uniq.map{|name|mod.instance_method(name)}+mod.singleton_methods(false).map{|name|mod.method(name)}
        expected=File.expand_path(file,__dir__)
        reject!('foreign WIT emitter method') unless methods.all?{|method|method.source_location && File.expand_path(method.source_location.first)==expected}
        methods.sort_by{|m|m.name.to_s}
      end
    end
    def source_binding
      files=Dir[File.join(__dir__,'*.{rb,rbs,wit}')]+Dir[File.join(__dir__,'generated/*.rbs')]+[File.expand_path('../chiburu/lib/execution_reachability_proof.rb',__dir__)]
      files << File.expand_path('../emission/assembly_body_partition.rb',__dir__)
      files.sort.to_h{|path|[path,Digest::SHA256.file(path).hexdigest]}
    end
    def metadata; metadata_for(@generator); end
    def metadata_for(generator)
      %i[@snapshot @active_methods @record_data @records @methods @method_table @class_table @restored @symbols @symbol_ids].to_h{|name|[name,Digest::SHA256.hexdigest(Marshal.dump(generator.instance_variable_get(name)))]}
    end
    def reject!(reason); raise Rejected,reason; end
  end
end
