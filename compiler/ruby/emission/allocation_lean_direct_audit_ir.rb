# frozen_string_literal: true
require_relative '../chiburu/lib/full_direct_assembly_audit_ir'

module ChiburuPrototype
  module ModuleIR
    # Audits the actual retained module, without extracting executable WAT.
    class AllocationLeanFullDirectAudit < FullDirectAssemblyAudit
      attr_reader :dispatcher_audit,:summary
      def initialize(assembly,logical_ids:,physical_ids:,aliases:,table:)
        raise Invalid,'assembly required' unless assembly.instance_of?(Assembly)
        raise Invalid,'invalid logical IDs' unless logical_ids.instance_of?(Array) && logical_ids.all? { |id| id.instance_of?(Integer) && id>=0 }
        raise Invalid,'invalid physical IDs' unless physical_ids.instance_of?(Array) && physical_ids.uniq==physical_ids && physical_ids.all? { |id| id.instance_of?(Integer) && id>=0 }
        raise Invalid,'alias map required' unless aliases.instance_of?(Hash)
        expected=logical_ids.sort
        raise Invalid,'invalid logical IDs' unless expected.uniq==expected && expected.all? { |id| id.instance_of?(Integer) && id>=0 }
        raise Invalid,'incomplete alias coverage' unless aliases.keys.sort==expected && aliases.values.uniq.sort==physical_ids.sort
        functions=assembly.definitions.grep(Function)
        fields=assembly.fields.select { |field| field.definition.instance_of?(Function) && aot_id(field.definition.id) }
        actual=fields.map { |field| field.definition.instance_of?(Function) && aot_id(field.definition.id) }.sort
        raise Invalid,'full direct emitted function count mismatch' unless actual==physical_ids.sort
        row_slot=IREPFrame::SLOTS.fetch(:row);opcode_slot=IREPFrame::SLOTS.fetch(:op)
        fields.each do |field|
          frame=field.value
          raise Invalid,'typed full-direct frame required' unless field.style==:frame && frame.instance_of?(IREPFrame) && frame.full_direct
          check_binding(field,frame.function(id:field.definition.id))
          field.definition.each_instruction do |instruction|
            if (instruction.op==:local_get || instruction.op==:local_set || instruction.op==:local_tee) && (instruction.arguments.first==row_slot || instruction.arguments.first==opcode_slot)
              raise Invalid,'full direct compiled body contains opcode fetch/dispatch'
            end
          end
        end
        aot=fields.map(&:definition)
        raise Invalid,'full direct AOT body contains generic vm_exec call' unless allocation_lean_call_counts(aot,target:'vm_exec').empty?
        functions.each { |function| reject_fallback_increment(function.body) }
        dispatch_fields=assembly.fields.select { |field| field.definition.id=='vm_exec_object_body' }
        raise Invalid,'full direct dispatcher missing or ambiguous' unless dispatch_fields.length==1
        dispatcher=dispatch_fields.first
        plan=dispatcher.value
        raise Invalid,'typed direct dispatcher required' unless dispatcher.style==:dispatch && plan.instance_of?(DirectDispatch) && plan.table==table
        expected_targets=expected.to_h { |id| [id,"vm_aot_#{aliases.fetch(id)}"] }
        raise Invalid,'dispatcher branch/alias map mismatch' unless plan.targets.transform_values(&:id)==expected_targets
        check_binding(dispatcher,plan.function(id:'vm_exec_object_body'))
        direct=[];indirect=[]
        functions.each do |function|
          function.each_instruction do |instruction|
            if (instruction.op==:call || instruction.op==:return_call) && instruction.arguments.first.instance_of?(Ref) && aot_id(instruction.arguments.first.id)
              direct << function.id
            elsif (instruction.op==:call_indirect || instruction.op==:return_call_indirect) && reference?(instruction.arguments.first,:type,'vm_aot_type')
              indirect << function.id
            end
          end
        end
        if table
          raise Invalid,'table mode has unaudited AOT callsites' unless direct.empty? && indirect==['vm_exec_object_body']
          expected_definitions=plan.table_definitions(maximum:nil)
          type=assembly.definitions.find { |item| item.kind==:type && item.id=='vm_aot_type' }
          slots=assembly.definitions.find { |item| item.kind==:table && item.id=='vm_aot_table' }
          raise Invalid,'AOT table type mismatch' unless type.instance_of?(FunctionType) && type.params==DirectDispatch::PARAMS && type.results==DirectDispatch::RESULTS
          raise Invalid,'AOT table slots mismatch' unless slots.instance_of?(Table) && slots.minimum==plan.span && slots.maximum.nil? && slots.elements.map(&:id)==plan.slots.map(&:id)
          if plan.holes.positive?
            unknown=assembly.fields.find { |field| field.definition.id=='vm_aot_unknown' }
            raise Invalid,'missing typed unknown AOT handler' unless unknown && unknown.style==:dispatch_unknown && unknown.value.instance_of?(DirectDispatch)
            raise Invalid,'unknown AOT handler binding mismatch' unless unknown.value.message_address==plan.message_address && unknown.value.exception_class==plan.exception_class
            check_binding(unknown,expected_definitions.last)
          end
          names=slots.elements.map { |ref| '$'+ref.id }
          @dispatcher_audit={'logical_id_slots'=>expected.length,'table_slot_count'=>plan.span,'hole_count'=>plan.holes,
            'direct_aot_callsite_count'=>0,'indirect_aot_callsite_count'=>1,'slot_alias_map_sha256'=>Digest::SHA256.hexdigest(JSON.generate(names)),
            'original_id_argument_preserved'=>true,'negative_and_out_of_range_ids'=>'NotImplementedError','hole_behavior'=>'NotImplementedError'}.freeze
        else
          raise Invalid,'direct mode has unaudited AOT callsites' unless indirect.empty? && direct.length==expected.length && direct.all? { |id| id=='vm_exec_object_body' }
          @dispatcher_audit={'logical_id_branches'=>expected.length,'aot_calls_with_original_id'=>direct.length,'all_direct_aot_calls'=>direct.length,'no_additional_aot_callers'=>true}.freeze
        end
        @summary={'backend'=>'module_ir_full_direct_audit','logical_functions'=>expected.length,'physical_functions'=>actual.length,
          'opcode_fetch_absent'=>true,'AOT_vm_exec_calls_absent'=>true,'fallback_increments_absent'=>true,'dispatcher_binding_valid'=>true}.freeze
        freeze
      end
      private
      def allocation_lean_call_counts(functions,target:)
        counts=Hash.new(0)
        functions.each do |function|
          raise Invalid,'function collection required' unless function.instance_of?(Function)
          function.each_instruction do |instruction|
            next unless instruction.op==:call || instruction.op==:return_call
            ref=instruction.arguments.first
            counts[function.id]+=1 if ref.instance_of?(Ref) && ref.kind==:function && ref.id==target
          end
        end
        counts.sort.to_h.freeze
      end
      def reference?(ref,kind,id) = ref.instance_of?(Ref) && ref.kind==kind && ref.id==id
      def aot_id(id)
        match=/\Avm_aot_(\d+)\z/.match(id)
        match && match[1].to_i
      end
      def check_binding(field,expected)
        return if field.definition.equal?(expected)
        raise Invalid,'emitted function differs from retained producer' unless field.definition.instance_of?(Function) && FunctionSemantics.key(field.definition)==FunctionSemantics.key(expected)
      end
      def reject_fallback_increment(sequence)
        sequence.each_with_index do |instruction,index|
          if instruction.op==:global_set && reference?(instruction.arguments.first,:global,'vm_fallback_steps') && index.positive? && sequence[index-1].op==:i64_add
            raise Invalid,'full direct output still increments generic fallback counter'
          end
          instruction.bodies.each { |body| reject_fallback_increment(body) }
        end
      end
    end
  end
end

module ChiburuPrototype
  # Use the allocation-lean equivalent only for the exact reviewed reference
  # implementation. Unknown future or redefined audits retain their own code.
  module AllocationLeanDirectAuditIR
    ORIGINAL=ModuleIR::FullDirectAssemblyAudit
    SOURCE=ORIGINAL.instance_method(:initialize).source_location.first.freeze
    SOURCE_SHA='c245c3ae1b96d03f620e804afff9bdde24dedad236cdbce4f1481618b7c17dd6'.freeze
    METHODS=(ORIGINAL.instance_methods(false)+ORIGINAL.private_instance_methods(false)).uniq.to_h { |name| [name,ORIGINAL.instance_method(name)] }.freeze
    CALL_COUNTS=ModuleIR::FunctionCalls.method(:counts)
    def self.supported?
      ModuleIR::FunctionCalls.method(:counts)==CALL_COUNTS &&
        METHODS.all? { |name,method| ORIGINAL.instance_method(name)==method } &&
        Digest::SHA256.file(SOURCE).hexdigest==SOURCE_SHA
    end
    module Factory
      def new(*args,**options,&block)
        return super unless equal?(ORIGINAL) && AllocationLeanDirectAuditIR.supported?
        ModuleIR::AllocationLeanFullDirectAudit.new(*args,**options,&block)
      end
    end
  end
  ModuleIR::FullDirectAssemblyAudit.singleton_class.prepend(AllocationLeanDirectAuditIR::Factory)
end
