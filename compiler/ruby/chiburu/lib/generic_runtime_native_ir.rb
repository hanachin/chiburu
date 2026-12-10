# frozen_string_literal: true
require_relative 'native_folded_recipe_ir'
require_relative 'vm_execution_native_ir'
require_relative 'vm_interpreter_ir'
require_relative 'runtime_main_plan'
module ChiburuPrototype
  module GenericRuntimeNativeIR
    ROOT = File.join(__dir__, 'native_ir')
    SHELL = File.join(ROOT, 'generic_runtime_shell.wat')
    TEMPLATE = ModuleIR::NativeFoldedRecipeIR::Template.load(File.join(ROOT, 'folded', 'generic_runtime_core.json'))
    SYMBOL_TEMPLATE = ModuleIR::NativeFoldedRecipeIR::Template.load(File.join(ROOT, 'folded', 'generic_runtime_symbol_helpers.json'))
    VM_SEND_TEMPLATE = ModuleIR::NativeFoldedRecipeIR::Template.load(File.join(ROOT,'folded','generic_runtime_vm_send.json'))
    APP_CALL_TEMPLATE = ModuleIR::NativeFoldedRecipeIR::Template.load(File.join(ROOT,'folded','generic_app_call.json'))
    FUNCTIONS = %w[vm_positional_count vm_string vm_add vm_array_add vm_numeric_value vm_compare vm_lexical vm_lexical_block_given vm_lexical_root vm_cell vm_upvar vm_set_upvar vm_string_compare vm_define_ivar vm_array_fill_store vm_class_eq vm_class_descendant vm_int_multiply vm_scalar_compare vm_enclosing_block vm_array_builtin vm_array_change].freeze
    ARRAY_FUNCTIONS = %w[vm_array_new vm_array_initialize].freeze

    def self.function_records(ids, output_ids: {})
      selected=Array(ids).map(&:to_s)
      source_fields=TEMPLATE.document.fetch('fields')+SYMBOL_TEMPLATE.document.fetch('fields')
      fields=source_fields.select { |field| field['kind']=='function' && selected.include?(field['id']) }
      raise ModuleIR::Invalid,"unknown generic helper #{(selected-fields.map { |field| field['id'] }).join(',')}" unless fields.length==selected.uniq.length
      if selected.include?('vm_string_compare') || selected.include?('vm_name')
        require_relative 'string_numeric_native_ir'
        fields=StringNumericNativeIR.transform_string_data_records(fields)
      end
      fields.map do |field|
        target=output_ids.fetch(field['id'],field['id'])
        target==field['id'] ? field : field.merge('id'=>target)
      end
    end

    def self.write_functions(ids, constants: {}, sequences: {}, definitions: {}, output_ids: {})
      fields=function_records(ids,output_ids:output_ids)
      ModuleIR::NativeFoldedRecipeIR::Template.new(TEMPLATE.document.merge('fields'=>fields)).bind(
        constants:constants,sequences:sequences,definitions:definitions
      ).write_fields
    end

    def self.write_array_abi_fields
      fields=[
        {'kind'=>'global','id'=>'__native_export__vm_array_abi','type'=>'i32','mutable'=>false,'value'=>1,'exports'=>['_vm_array_abi']},
        {'kind'=>'function','id'=>'vm_array_data','params'=>[['v','i64']],'locals'=>[],'results'=>['i32'],'exports'=>[],
         'body'=>[{'op'=>'i32_load','arguments'=>[40,4],'children'=>[{'op'=>'i32_wrap_i64','arguments'=>[],'children'=>[{'op'=>'local_get','arguments'=>['v'],'children'=>[],'bodies'=>[],'results'=>[]}],'bodies'=>[],'results'=>[]}],'bodies'=>[],'results'=>[]}]}
      ]
      ModuleIR::NativeFoldedRecipeIR::Template.new('schema'=>'chiburu.native-folded-ir','version'=>1,'fields'=>fields).bind.write_fields
    end

    def self.write_vm_send(generator)
      require_relative 'native_value_vm_send_ir'
      record=VM_SEND_TEMPLATE.document.fetch('fields').first
      record=replace_vm_send_fallback(record)
      transformed=NativeValueVmSendIR.transform(record,generator)
      require_relative 'object_vm_send_ir'
      transformed=ObjectVmSendIR.transform(transformed,generator)
      ModuleIR::NativeFoldedRecipeIR::Template.new('schema'=>'chiburu.native-folded-ir','version'=>1,'fields'=>[transformed])
        .bind(sequences:{builtins:ModuleIR::NativeInstructionTreeAdapter.fold_sequence(generator.builtins_nodes)}).write_fields
    end

    # VmExecutionExt historically changed the final vm_send failure after the
    # generic runtime template had been assembled. Keep that change structural
    # now that vm_send is emitted from a folded record.
    def self.replace_vm_send_fallback(record)
      body=record.fetch('body')
      fallback=body.last
      expected_call={'op'=>'call','arguments'=>['vm_error'],'children'=>[
        {'op'=>'i32_const','arguments'=>[{'binding'=>'method_error_class'}],'children'=>[],'bodies'=>[],'results'=>[]}
      ],'bodies'=>[],'results'=>[]}
      unless fallback && fallback['op']=='return' && fallback.fetch('children',[])[1]==expected_call
        raise ModuleIR::Invalid,'generic vm_send final fallback structural site changed'
      end
      missing={'op'=>'call','arguments'=>['vm_missing_exception'],'children'=>[
        {'op'=>'local_get','arguments'=>['name'],'children'=>[],'bodies'=>[],'results'=>[]},
        {'op'=>'local_get','arguments'=>['argv'],'children'=>[],'bodies'=>[],'results'=>[]},
        {'op'=>'local_get','arguments'=>['argc'],'children'=>[],'bodies'=>[],'results'=>[]},
        {'op'=>'local_get','arguments'=>['self'],'children'=>[],'bodies'=>[],'results'=>[]}
      ],'bodies'=>[],'results'=>[]}
      replacement=fallback.merge('children'=>fallback.fetch('children').dup)
      replacement['children'][1]=missing
      record.merge('body'=>body[0...-1]+[replacement])
    end

    def self.template(generator, compatibility:true)
      interpreter = ModuleIR::VMInterpreter.new(records: generator.records, continuation: !!generator.instance_variable_get(:@enum_continuation), method_aot: !!generator.instance_variable_get(:@method_aot),
        reference_backtrace: generator.respond_to?(:reference_backtrace?) && generator.reference_backtrace?)
      generator.instance_variable_set(:@vm_interpreter_ir, interpreter)
      plan=ModuleIR::RuntimeMainPlan.shell
      generator.instance_variable_set(:@runtime_main_plan,plan)
      plan.capture(:native_generic_app_call) { APP_CALL_TEMPLATE.bind(constants:{root:generator.root,call_symbol:generator.call_symbol}).write_fields }
      require_relative 'object_shell_native_ir'
      %w[class parent lookup constant is_a closure class_value].each do |slot|
        plan.capture("native_object_shell_#{slot}".to_sym) { ChiburuPrototype::ObjectShellNativeIR.write(generator,slot) }
      end
      plan.capture(:native_generic_vm_name) { GenericRuntimeNativeIR.write_functions(['vm_name'],constants:{name_count:generator.name_count,name_table:generator.name_table},output_ids:{'vm_name'=>'vm_name_saved'}) }
      require_relative 'native_collection_runtime_ir'
      plan.capture(:native_generic_vm_instance) { ModuleIR::NativeCollectionRuntimeIR.vm_instance_fields(generator) }
      %w[vm_error vm_enter vm_keyword vm_keywords_left vm_optional_count].each do |id|
        ids=id=='vm_enter' ? %w[vm_keyword_slot vm_enter vm_promote_keywords vm_expanded_keyword_send] : [id]
        plan.capture("native_execution_#{id}".to_sym) { VmExecutionNativeIR.write_execution_fields(generator,ids) }
      end
      FUNCTIONS.each do |id|
        constants = case id
        when 'vm_define_ivar' then {instance_presence: generator.instance_presence}
        when 'vm_array_builtin'
          require_relative 'array_operations'
          {frozen_error_class: generator.frozen_error_class, argument_error_class: generator.argument_error_class,
           type_error_class: generator.type_error_class}.merge(ChiburuPrototype::ArrayOperations::READ.to_h { |name,value| ["array_read_#{name}",value] })
        when 'vm_array_change'
          require_relative 'array_operations'
          {frozen_error_class: generator.frozen_error_class, argument_error_class: generator.argument_error_class,
           type_error_class: generator.type_error_class}.merge(ChiburuPrototype::ArrayOperations::CHANGE.to_h { |name,value| ["array_change_#{name}",value] })
        else {}
        end
        plan.capture("native_generic_#{id}".to_sym) { GenericRuntimeNativeIR.write_functions([id],constants:constants) }
      end
      records = ModuleIR::NativeCollectionRuntimeIR.array_callback_constructor_records(generator, continuation: !!generator.instance_variable_get(:@enum_continuation))
      ARRAY_FUNCTIONS.each do |id|
        selected = records.select { |field| field['id']==id }
        raise Unsupported, "typed generic helper #{id} missing" unless selected.length==1
        plan.capture("native_generic_#{id}".to_sym) { ModuleIR::NativeFoldedRecipeIR::Template.new('schema'=>'chiburu.native-folded-ir','version'=>1,'fields'=>selected).bind.write_fields }
      end
      compatibility ? plan.template_text(interpreter:interpreter) : ''
    end
  end

  # Generate#generate resolves this placeholder after runtime-template
  # transforms and dispatcher setup, exactly where legacy {{builtins}} was
  # interpolated. This keeps builtin construction and blob allocation late.
  class GenericGenerator
    def native_generic_vm_send = GenericRuntimeNativeIR.write_vm_send(self)
  end
end
