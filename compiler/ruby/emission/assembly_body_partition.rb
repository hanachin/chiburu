# frozen_string_literal: true
require_relative '../chiburu/lib/module_assembly_ir'
require_relative '../chiburu/lib/function_analysis_ir'
module ChiburuPrototype
  module ModuleIR
    # Pure structural application of an independently authorized logical body
    # partition. Never calls a generator, allocates heap data or issues semantic
    # deletion authority. Shared physical bodies may outlive their original ID.
    class AssemblyBodyPartition
      Result=Struct.new(:assembly,:report,keyword_init:true)
      def self.apply(assembly, all_ids:, keep_ids:)
        raise Invalid,'Assembly required' unless assembly.instance_of?(Assembly)
        unless [all_ids,keep_ids].all?{|ids|ids.is_a?(Array) && ids.all?{|id|id.is_a?(Integer) && id>=0} && ids==ids.uniq.sort} && (keep_ids-all_ids).empty?
          raise Invalid,'invalid logical body partition'
        end
        raise Invalid,'indirect dispatch requires a separate proof' if assembly.definitions.any?{|d|d.is_a?(Table)}
        dispatchers=assembly.fields.select{|field|field.style==:dispatch}
        raise Invalid,'one direct IREP dispatcher required' unless dispatchers.length==1
        field=dispatchers.first;old=field.value
        raise Invalid,'unexpected IREP dispatcher' unless field.definition.id=='vm_exec_object_body' && !old.table
        raise Invalid,'dispatcher does not cover all logical IDs' unless old.targets.keys==all_ids
        physical=assembly.fields.select{|f|f.definition.is_a?(Function) && /\Avm_aot_\d+\z/.match?(f.definition.id)}.to_h{|f|[f.definition.id,f]}
        raise Invalid,'physical bodies differ from dispatch targets' unless old.targets.values.map(&:id).uniq.sort==physical.keys.sort
        aliases=old.targets.to_h do |id,ref|
          match=/\Avm_aot_(\d+)\z/.match(ref.id)
          raise Invalid,'non-IREP dispatch target' unless ref.kind==:function && match
          [id,Integer(match[1],10)]
        end
        plan=DirectDispatch.new(ids:keep_ids,aliases:aliases,table:false,
          message_address:old.message_address,exception_class:old.exception_class)
        keep_physical=plan.targets.values.map(&:id).uniq.sort
        fields=assembly.fields.filter_map do |candidate|
          if candidate.equal?(field)
            AssemblyField.new(:dispatch,plan,**field.options)
          elsif candidate.definition.is_a?(Function) && physical.key?(candidate.definition.id) && !keep_physical.include?(candidate.definition.id)
            nil
          else
            candidate
          end
        end
        selected=Assembly.new(fields) # Reject dangling direct references.
        report={'version'=>'assembly-body-partition-v1','deletion_authority'=>false,
          'logical_retained'=>keep_ids,'logical_removed'=>all_ids-keep_ids,
          'physical_retained'=>keep_physical,'physical_removed'=>physical.keys.sort-keep_physical,
          'preserved_aliases'=>keep_ids.to_h{|id|[id.to_s,aliases.fetch(id)]},
          'all_other_fields_identical'=>true,'heap_allocation_performed'=>false,
          'generator_invocations'=>0}
        Result.new(assembly:selected,report:ModuleIR.freeze_copy(report)).freeze
      end
    end
  end
end
