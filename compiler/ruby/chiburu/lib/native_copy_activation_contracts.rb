# frozen_string_literal: true
require_relative 'native_lifecycle_activation_contracts'
require_relative 'native_constant_mutation_effects'
module ChiburuPrototype
  module NativeCopyActivationContracts
    DEFERRED=%w[initialize_clone initialize_dup].freeze
    PRODUCERS={'clone'=>%w[initialize_clone initialize_copy],'dup'=>%w[initialize_dup initialize_copy]}.freeze
    module_function
    def declaration
      {'schema'=>'native-copy-activation-v1','deferred_selectors'=>DEFERRED,
        'producers'=>PRODUCERS,'lookup'=>{'owner'=>'$vm_object_copy','callee'=>'$vm_lookup',
        'count'=>1,'classification'=>'metadata_only_lookup','retention_rule'=>'preserve_lookup_and_method_metadata'},
        'copy_callers'=>{'owner'=>'$vm_send','clone_flags'=>[0,0,1,1],'receiver'=>'self','parent'=>'parent'}}
    end
    def project(audit:,generator:,snapshot:,lifecycle_inventory:)
      denied={'enabled'=>false,'selection_authorized'=>false,'retention_authorized'=>false}
      return denied.merge('reason'=>'copy DSL mismatch') unless
        JSON.parse(File.read(File.join(__dir__,'native_copy_activation_contracts.json'))) == declaration
      return denied.merge('reason'=>'current constructor source inventory is required') unless
        lifecycle_inventory.is_a?(Hash) && lifecycle_inventory['compiler_context_validated'] == true &&
        lifecycle_inventory['source_pins_complete'] == true && lifecycle_inventory['emitter_source_boundary_complete'] == true &&
        lifecycle_inventory['native_edge_inventory_complete'] == true
      return denied.merge('reason'=>'current in-process Host audit and reviewed runtime are required') unless
        audit.instance_of?(NativeRuntimeEdgeAudit::Result) && audit.entry_contract == 'host_call_json_env' &&
        audit.coverage_complete? && audit.validate_for_compiler_context(generator:generator,snapshot:snapshot,emitted_wat:audit.emitted_wat) &&
        NativeConstantMutationEffects.runtime_source_identity['supported'] == true
      inventory=lookup_inventory(audit.report,audit.emitted_symbol_ids)
      return denied.merge('reason'=>'copy lookup inventory mismatch','lookup_inventory'=>inventory) unless inventory['complete']
      parser=NativeRuntimeEdgeAudit::Analyzer.new(audit.emitted_wat,audit.emitted_symbol_ids)
      callers=helper_callers(parser)
      references=parser.instance_variable_get(:@code).scan(/\$vm_object_copy(?=[\s()])/n).length
      return denied.merge('reason'=>'copy helper producer inventory mismatch','callers'=>callers) unless
        callers_valid?(callers) && references == callers.length+1
      {'enabled'=>true,'helper_symbol_references'=>references,'lookup_inventory'=>inventory,'callers'=>callers,
        'source_scope'=>'current native lifecycle pins and complete 65-file runtime identity',
        'deferred_selectors'=>DEFERRED,'producers'=>PRODUCERS,
        'selection_authorized'=>false,'retention_authorized'=>false}
    rescue StandardError,SystemStackError => error
      {'enabled'=>false,'reason'=>"copy lifecycle failed closed: #{error.class}",
        'selection_authorized'=>false,'retention_authorized'=>false}
    end
    def lookup_inventory(report,symbols)
      rows=report.fetch('native_edges').select { |r| (Array(r['selector_superset_names']) & DEFERRED).any? }
      expression="(select (i32.const #{symbols.fetch('initialize_clone')}) (i32.const #{symbols.fetch('initialize_dup')}) (local.get $clone))"
      valid=rows.one? && rows.all? do |row|
        row['owner']=='$vm_object_copy' && row['callee']=='$vm_lookup' &&
          row['selector_superset_names']==DEFERRED && row['selector_expression']==expression &&
          row['classification']=='metadata_only_lookup' && row['retention_rule']=='preserve_lookup_and_method_metadata' &&
          row['owner_function_sha256']==report.fetch('native_function_sha256')['$vm_object_copy'] &&
          row['owner_function_sha256'].is_a?(String) && row['owner_function_sha256'].match?(/\A[0-9a-f]{64}\z/) &&
          row['site_id'].is_a?(String) && row['site_id'].match?(/\A[0-9a-f]{64}\z/)
      end
      {'complete'=>valid,'rows'=>rows}
    rescue StandardError
      {'complete'=>false,'rows'=>[]}
    end
    def helper_callers(parser)
      code=parser.instance_variable_get(:@code); rows=[]
      code.to_enum(:scan,/\(\s*(?:call|return_call)\s+\$vm_object_copy(?=[\s(])/n).each do
        m=Regexp.last_match; node=parser.send(:expression_at,m.begin(0)); owner=parser.send(:owner_at,m.begin(0))
        rows << {'owner'=>owner&.name,'expression'=>code.byteslice(m.begin(0),node.finish-m.begin(0)).gsub(/\s+/,' ')}
      end
      rows
    end
    def callers_valid?(rows)
      return false unless rows.is_a?(Array) && rows.length==4
      flags=rows.map do |row|
        return false unless row['owner']=='$vm_send'
        m=/\A\(call \$vm_object_copy \(local.get \$self\) \(i32.const ([01])\) \(local.get \$parent\)\)\z/.match(row['expression'])
        return false unless m
        m[1].to_i
      end
      flags.sort == [0,0,1,1]
    rescue StandardError
      false
    end
  end
end
