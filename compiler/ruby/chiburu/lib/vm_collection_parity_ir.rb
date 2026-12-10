# frozen_string_literal: true
require_relative 'module_ir'
require_relative 'native_instruction_tree_adapter'

module ChiburuPrototype
  module ModuleIR
    # Typed dynamic builtin fragments for VMCollectionParity.
    module VMCollectionParityIR
      module_function

      # Equivalent to the Array#+ arm in VMCollectionParity#builtins.
      # Local indexes match vm_send in generic_runtime.wat.
      def array_plus_builtin(symbol_id:, argument_error_class:)
        fail_arity = [
          local(3), const32(1), ins(:i32_ne),
          Instruction.new(:if, bodies: [[
            const32(1), const32(argument_error_class), call('vm_error'), const64(0), ins(:return)
          ]], results: [])
        ]
        [
          local(8), const32(2), ins(:i32_eq),
          local(1), const32(symbol_id), ins(:i32_eq), ins(:i32_and),
          Instruction.new(:if, bodies: [[
            *fail_arity,
            local(0), *load64(local(2)), local(4), call('vm_collection_array_plus'), ins(:return)
          ]], results: [])
        ].freeze
      end

      def enum_builtin_nodes(symbol_ids:, argument_error_class:)
        names=%w[__enum_target __enum_method __enum_arguments __enum_each __enum_feed __enum_rewind __enum_stop_result]
        missing=names.reject { |name| symbol_ids.key?(name) }
        raise ModuleIR::Invalid, "missing VM collection enum selector IDs: #{missing.join(', ')}" unless missing.empty?
        local_get=->(index){Instruction.new(:local_get,arguments:[index])}
        c32=->(n){Instruction.new(:i32_const,arguments:[n])}
        c64=->(n){Instruction.new(:i64_const,arguments:[n])}
        ins=->(op){Instruction.new(op)}
        call=->(id,*args){[*args.flat_map{|arg|arg.is_a?(Array) ? arg : [arg]},Instruction.new(:call,arguments:[Ref.new(:function,id)])]}
        load32=->(addr,offset=0){[*addr,Instruction.new(:i32_load,arguments:[Ref.new(:memory,'linear_memory'),offset,4])]}
        load64=->(addr,offset=0){[*addr,Instruction.new(:i64_load,arguments:[Ref.new(:memory,'linear_memory'),offset,8])]}
        ret=->(value){[c32.call(0),*value,c64.call(0),ins.call(:return)]}
        arm=->(selector,body,kind=true){
          condition=[local_get.call(1),c32.call(symbol_ids.fetch(selector)),ins.call(:i32_eq)]
          if kind
            condition=[local_get.call(8),c32.call(15),ins.call(:i32_eq),*condition,ins.call(:i32_and)]
          end
          [*condition,Instruction.new(:if,bodies:[body],results:[])]
        }
        args_value=[*load32.call(local_get.call(7),68),ins.call(:i32_eqz),Instruction.new(:if,bodies:[
          [*call.call('new_array',c32.call(0))],
          [*load32.call(local_get.call(7),68),Instruction.new(:i64_extend_i32_u)]
        ],results:[:i64])]
        enum_method=call.call('vm_native_enum_name',*load32.call(local_get.call(7),40))
        enum_method=[*enum_method,Instruction.new(:i64_extend_i32_u),c64.call(3),ins.call(:i64_shl),c64.call(3),ins.call(:i64_or)]
        arms=[]
        arms.concat(arm.call('__enum_target',ret.call(load64.call(local_get.call(7),32))))
        arms.concat(arm.call('__enum_method',ret.call(enum_method)))
        arms.concat(arm.call('__enum_arguments',ret.call([*args_value])))
        arms.concat(arm.call('__enum_each',[*call.call('vm_collection_enum_each',local_get.call(0),local_get.call(2),local_get.call(3),local_get.call(4),local_get.call(5)),ins.call(:return)]))
        feed=[local_get.call(3),c32.call(1),ins.call(:i32_ne),Instruction.new(:if,bodies:[[
          c32.call(1),*call.call('vm_error',c32.call(argument_error_class)),c64.call(0),ins.call(:return)
        ]],results:[])]
        feed.concat([*call.call('vm_collection_enum_feed',local_get.call(7),*load64.call(local_get.call(2))),ins.call(:return)])
        arms.concat(arm.call('__enum_feed',feed))
        rewind=[*call.call('vm_collection_enum_reset',local_get.call(7)),*ret.call(local_get.call(0))]
        arms.concat(arm.call('__enum_rewind',rewind))
        arms.concat(arm.call('__enum_stop_result',ret.call(call.call('vm_collection_enum_result',local_get.call(0))),false))
        arms
      end

      def local(index) = Instruction.new(:local_get, arguments: [index])
      def const32(value) = Instruction.new(:i32_const, arguments: [value])
      def const64(value) = Instruction.new(:i64_const, arguments: [value])
      def call(id) = Instruction.new(:call, arguments: [Ref.new(:function, id)])
      def ins(op) = Instruction.new(op)
      def load64(address, offset = 0) = [address, Instruction.new(:i64_load, arguments: [Ref.new(:memory, 'linear_memory'), offset, 8])]
    end

    # Prepared prepend module for the folded builtins hook. Its placement in
    # the GenericGenerator prepend chain is proposed separately.
    module VMCollectionParityTypedBuiltins
      LOCAL_NAMES = {0=>'self',1=>'name',2=>'argv',3=>'argc',4=>'parent',5=>'block',6=>'id',7=>'p',8=>'kind',9=>'init_value',10=>'v',11=>'s',12=>'t'}.freeze

      def builtins_ir
        enum_nodes= if enum_support?
          VMCollectionParityIR.enum_builtin_nodes(symbol_ids:@symbol_ids,argument_error_class:argument_error_class)
        else
          []
        end
        plus=VMCollectionParityIR.array_plus_builtin(symbol_id:@symbol_ids.fetch('+'),
          argument_error_class:argument_error_class)
        own=NativeInstructionTreeAdapter.sequence(enum_nodes+plus,locals:LOCAL_NAMES)
        base=super
        own+base
      end
    end
  end
end
