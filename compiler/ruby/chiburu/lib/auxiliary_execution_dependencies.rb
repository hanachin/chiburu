# frozen_string_literal: true
require 'digest'
require 'json'
require_relative 'assembly_pruner_ir'
require_relative 'closed_entry_effect_slice'
module ChiburuPrototype
  module AuxiliaryExecutionDependencies
    VERSION='auxiliary-execution-dependencies-v1-reconstructed'.freeze
    SOURCE_SHA256=Digest::SHA256.file(__FILE__).hexdigest.freeze
    module_function
    def inventory(assembly,snapshot)
      ir=ModuleIR
      raise Unsupported,'auxiliary scope requires no tables' if assembly.definitions.any?{|d|d.is_a?(ir::Table)}
      raise Unsupported,'auxiliary scope requires direct calls' if assembly.function_structures.values.any?{|v|v[:indirect_call]}
      fixed=snapshot.fetch('core_fixed_definitions').values.to_h{|d|[d.fetch('id'),d]}
      records=snapshot.fetch('ireps').to_h{|r|[r.fetch('id'),r]}
      pruner=ir::AssemblyPruner.new(functions:{})
      dependencies=Hash.new{|h,k|h[k]=[]};sites=[]
      assembly.fields.each do |field|
        function=field.definition;next unless function.is_a?(ir::Function)
        raise Unsupported,'fixed dispatcher is exported' if function.id=='core_fixed_send' && !field.exports.empty?
        next unless assembly.function_structures.fetch(function).fetch(:references).any?{|ref|ref.kind==:function && ref.id=='core_fixed_send'}
        expected,escaped,calls=pruner.call_index(field)
        raise Unsupported,'fixed dispatcher reference escapes' if escaped['core_fixed_send']
        rows=calls['core_fixed_send']
        raise Unsupported,'incomplete fixed call syntax census' unless rows.size==expected['core_fixed_send']
        next if rows.empty?
        match=/\Avm_aot_(\d+)\z/.match(function.id)
        raise Unsupported,'fixed call outside a single IREP frame' unless field.style==:frame && match
        caller_id=match[1].to_i;record=records.fetch(caller_id);targets=rows.map{|args|args[0]}
        raise Unsupported,'dynamic or undeclared fixed target' unless targets.all?{|id|id.is_a?(Integer)&&fixed.key?(id)}
        source=record.fetch('instructions').filter_map{|i|i.dig('core_fixed','id')}
        raise Unsupported,'fixed source and emission disagree' unless targets.sort==source.sort
        targets.each{|target|dependencies[target] << caller_id}
        sites << {'caller_irep'=>caller_id,'function'=>function.id,'targets'=>targets}
      end
      records.each_value do |record|
        next unless record.fetch('instructions').any?{|i|i['core_fixed']}
        raise Unsupported,'source fixed call lacks emitting function' unless sites.any?{|site|site['caller_irep']==record['id']}
      end
      {'version'=>VERSION,'fixed_dependencies'=>dependencies.transform_values{|v|v.uniq.sort},
        'fixed_retention_ids'=>fixed.keys.sort,
        'enum_retention_ids'=>snapshot.fetch('native_enum_step_definitions').values.uniq.sort,
        'fixed_producer_sites'=>sites,'deletion_authority'=>false}
    end
    def assess(snapshot:,audit:,generator:,authority:)
      checks={'current_host_audit'=>audit.instance_of?(NativeRuntimeEdgeAudit::Result) && audit.entry_contract=='host_call_json_env' &&
        audit.validate_for_compiler_context(generator:generator,snapshot:snapshot,emitted_wat:audit.emitted_wat)==true,
        'native_coverage_complete'=>audit && audit.coverage_complete? == true,
        'source_current'=>Digest::SHA256.file(__FILE__).hexdigest==SOURCE_SHA256,
        'canonical_core_authority'=>authority.instance_of?(RubyReentryContracts::Authority)}
      return {'enabled'=>false,'checks'=>checks} unless checks.values.all?
      result=inventory(generator.module_assembly_ir,snapshot)
      ids=result['fixed_retention_ids']+result['enum_retention_ids']+result['fixed_producer_sites'].map{|r|r['caller_irep']}
      raise Unsupported,'noncanonical helper or caller' unless ids.uniq.all?{|id|authority.permits?(snapshot,id)}
      result.merge('enabled'=>true,'checks'=>checks,
        'closed_entry_slice'=>ClosedEntryEffectSlice.new(snapshot).prove,
        'snapshot_sha256'=>Digest::SHA256.hexdigest(JSON.generate(snapshot)),
        'retention_policy'=>'retain all native-table helper bodies; no independent helper execution for a fully closed entry',
        'generic_enumerator_deferral_restored'=>false)
    rescue StandardError,SystemStackError => error
      {'enabled'=>false,'checks'=>checks,'reason'=>"#{error.class}: #{error.message}"}
    end
    def closed?(plan) = plan && plan['enabled']==true && plan.dig('closed_entry_slice','supported')==true
    def validate!(plan,snapshot,audit:,generator:)
      return unless plan && plan['enabled']
      raise Unsupported,'auxiliary source changed' unless Digest::SHA256.file(__FILE__).hexdigest==SOURCE_SHA256 &&
        Digest::SHA256.file(File.join(__dir__,'closed_entry_effect_slice.rb')).hexdigest==ClosedEntryEffectSlice::SOURCE_SHA256
      raise Unsupported,'auxiliary input changed' unless Digest::SHA256.hexdigest(JSON.generate(snapshot))==plan['snapshot_sha256']
      raise Unsupported,'auxiliary native audit invalidated' unless audit.validate_for_compiler_context(generator:generator,snapshot:snapshot,emitted_wat:audit.emitted_wat)==true
    end
  end
end
