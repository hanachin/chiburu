# frozen_string_literal: true
require 'json'
require_relative 'native_folded_recipe_ir'
require_relative 'native_instruction_tree_adapter'
require_relative 'core_operations_runtime_ir'

module ChiburuPrototype
  module ObjectBuiltinNativeIR
    module_function

    def node(op,arguments:[],children:[],bodies:[],results:[])
      {'op'=>op.to_s,'arguments'=>arguments,'children'=>children,'bodies'=>bodies,'results'=>results}
    end
    def local(name) = node(:local_get,arguments:[name.to_s])
    def call(name,*args) = node(:call,arguments:[name.to_s],children:args)
    RECIPE_PATH=File.expand_path('native_ir/object_builtin_recipes.json',__dir__)
    def object_recipe
      @object_recipe ||= ModuleIR.freeze_copy(JSON.parse(File.binread(RECIPE_PATH)))
    end

    REFLECTIVE_SEND = %w[send __send__ public_send].freeze

    # vm_name returns zero for values outside String and Symbol. Reject that
    # sentinel before dispatch or method_missing tries to format a symbol.
    def reflective_send_body(generator, name, literals)
      ir = CoreRuntimeIR
      argv = ir.get(:argv)
      argc = ir.get(:argc)
      selector = ir.node(:i64_load, argv, args:[0, 8])
      text = ->(value) do
        address = literals[value] ||= generator.blob(value.b)
        ir.call('string_copy', ir.c(address), ir.c(value.bytesize))
      end
      raise_error = ->(klass, message) do
        ir.ret(ir.c(1), ir.call('vm_exception_new', ir.c(generator.cid(klass)), message, ir.c(1), ir.z, ir.z), ir.z)
      end
      invalid_name = [
        ir.call('vm_inspect', selector, ir.c(0)),
        ir.node(:local_set, args:['t']), ir.node(:local_set, args:['v']), ir.node(:local_set, args:['s']),
        ir.guard(ir.get(:s), ir.ret(ir.get(:s), ir.get(:v), ir.get(:t))),
        raise_error.call('TypeError', ir.call('string_concat', ir.get(:v), text.call(' is not a symbol nor a string')))
      ]
      [
        ir.guard(ir.node(:i32_eqz, ir.call('vm_positional_count', argc)),
                 raise_error.call('ArgumentError', text.call('no method name given'))),
        ir.node(:local_set, ir.call('vm_name', selector), args:['id']),
        ir.guard(ir.node(:i32_eqz, ir.get(:id)), *invalid_name),
        ir.node(:global_set, ir.c(name == 'public_send' ? 0 : 1), args:['vm_object_allow_private']),
        ir.ret(ir.call('vm_send', ir.get(:self), ir.get(:id), ir.node(:i32_add, argv, ir.c(8)),
                       ir.node(:i32_sub, argc, ir.c(1)), ir.get(:parent), ir.get(:block)))
      ]
    end

    # Bind the checked-in structural translation of the archived object arms.
    # This is a JSON/typed-IR path only; runtime generation never reads or parses
    # WAT. Each arm remains separately filterable for the legacy trim policy.
    def nodes(generator)
      has_main=!!generator.instance_variable_get(:@snapshot)['main_object_id']
      recipe=object_recipe.fetch(has_main ? 'main' : 'no_main')
      constants={}
      literals = {}
      recipe.fetch('blob_plan').each_with_index do |hex,index|
        literal = [hex].pack('H*').b
        constants["blob:#{index}"] = literals[literal] = generator.blob(literal)
      end
      symbols=generator.instance_variable_get(:@symbol_ids)
      required=generator.instance_variable_get(:@required_builtins)||[]
      trim=generator.instance_variable_get(:@trim)
      dynamic=generator.instance_variable_get(:@dynamic_names)
      emitted=generator.instance_variable_get(:@emitted_builtins)
      selected=recipe.fetch('arms').select do |arm|
        name=arm.fetch('selector')
        include_arm=name=='__method_group__' || (symbols.key?(name) && (!trim || dynamic || required.include?(name)))
        emitted << name if include_arm && name!='__method_group__' && emitted
        include_arm
      end
      selected=selected.map do |arm|
        name = arm.fetch('selector')
        if REFLECTIVE_SEND.include?(name)
          branch = arm.fetch('body').fetch(0)
          next arm.merge('body' => [branch.merge('bodies' => [reflective_send_body(generator, name, literals)])])
        end
        next arm unless name=='__method_group__'
        group=arm.fetch('body').fetch(0)
        methods=group.fetch('bodies').fetch(0).select do |branch|
          binding=branch.dig('children',0,'children',1,'arguments',0,'binding')
          raise ModuleIR::Invalid,'object method selector binding missing' unless binding&.start_with?('sid:')
          symbols.key?(binding.delete_prefix('sid:'))
        end
        arm.merge('body'=>[group.merge('bodies'=>[methods])])
      end
      binding_keys=[]
      collect_bindings=->(value) do
        case value
        when Hash
          binding_keys << value['binding'] if value['binding'].is_a?(String)
          value.each_value{|child|collect_bindings.call(child)}
        when Array then value.each{|child|collect_bindings.call(child)}
        end
      end
      collect_bindings.call(selected)
      binding_keys.uniq.each do |key|
        constants[key]=if key.start_with?('sid:')
          symbols.fetch(key.delete_prefix('sid:'))
        elsif key.start_with?('cid:')
          generator.public_send(:cid,key.delete_prefix('cid:'))
        elsif key.start_with?('blob:')
          next
        end
      end
      %w[Object Module Class Method UnboundMethod Kernel ArgumentError TypeError FrozenError NameError RuntimeError NoMethodError].each do |name|
        constants["cid:#{name}"]=generator.public_send(:cid,name)
      end
      if has_main
        main_id=generator.instance_variable_get(:@snapshot).fetch('main_object_id')
        constants['main_object_address']=generator.instance_variable_get(:@restored).offsets.fetch(main_id)
      end
      field={'kind'=>'function','id'=>'object_builtin_sequence','params'=>recipe.fetch('params'),
        'locals'=>recipe.fetch('locals'),'results'=>['i32','i64','i64'],'exports'=>[],
        'body'=>selected.flat_map{|arm|arm.fetch('body')}}
      template=ModuleIR::NativeFoldedRecipeIR::Template.new({'schema'=>'chiburu.native-folded-ir','version'=>1,'fields'=>[field]})
      template.bind(constants:constants).function(field).body
    end

    def typed_nodes(generator)
      nodes(generator)
    end

  end

  module VmObjectParityNativeBuiltins
    def builtins_ir
      previous=super
      previous=ObjectBuiltinNativeIR.rewrite_exec_helpers(previous)
      object_nodes=ObjectBuiltinNativeIR.typed_nodes(self)
      if !object_nodes.empty? && object_nodes.first.is_a?(ModuleIR::Instruction)
        object_nodes=ModuleIR::NativeInstructionTreeAdapter.sequence(object_nodes,locals:ModuleIR::GenericGeneratorBuiltinsIR::LOCAL_NAMES)
      end
      object_nodes+previous
    end
  end

  module ObjectBuiltinNativeIR
  module_function
  # Replace the two generic vm_exec call shapes that VmObjectParity historically
  # rewrote in its builtins string pass. The match is over typed folded records.
  def rewrite_exec_helpers(sequence)
    return sequence unless sequence.is_a?(Array)
    items=sequence.map do |item|
      if item.is_a?(Hash)
        copy=item.dup
        %w[children bodies results].each do |key|
          value=copy[key]
          copy[key]=value.is_a?(Array) ? value.map { |child| child.is_a?(Array) ? rewrite_exec_helpers(child) : rewrite_exec_helpers([child]).first } : value
        end
        copy
      else
        item
      end
    end
    closure_ops=%w[local_get i32_load local_get i64_load local_get local_get i64_const local_get i64_load i32_wrap_i64 local_get i32_load i32_const i32_and call]
    method_ops=%w[local_get local_get local_get local_get local_get i32_const i32_const call]
    i=0
    while i<items.length
      if match_exec_shape?(items,i,closure_ops,:closure)
        items[i,closure_ops.length]=[local('p'),local('argv'),local('argc'),local('block'),call('vm_object_call_closure')]
        i+=5
      elsif match_exec_shape?(items,i,method_ops,:method)
        items[i,method_ops.length]=[local('id'),local('v'),local('argv'),local('argc'),local('block'),
          node(:global_get,arguments:['vm_found_owner']),node(:global_get,arguments:['vm_found_name']),
          node(:global_get,arguments:['vm_found_body']),call('vm_object_exec_method')]
        i+=9
      else
        i+=1
      end
    end
    items
  end

  def match_exec_shape?(items,index,ops,kind)
    slice=items[index,ops.length]
    return false unless slice && slice.length==ops.length && slice.all?{|x|x.is_a?(Hash)}
    return false unless slice.map{|x|x['op']}==ops
    return false unless slice.last.dig('arguments',0)=='vm_exec'
    if kind==:closure
      slice[0].dig('arguments',0)=='p' && slice[1].dig('arguments',0)==32 &&
        slice[3].dig('arguments',0)==40 && slice[11].dig('arguments',0)==36
    else
      slice[0].dig('arguments',0)=='id' && slice[1].dig('arguments',0)=='v' &&
        slice[5].dig('arguments')==[0] && slice[6].dig('arguments')==[1]
    end
  end
  end
end
