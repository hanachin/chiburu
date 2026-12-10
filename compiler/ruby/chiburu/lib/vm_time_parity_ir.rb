# frozen_string_literal: true
require_relative 'module_ir'
require_relative 'native_instruction_tree_adapter'

module ChiburuPrototype
  module ModuleIR
    # Typed imports and inline builtin arms for VmTimeParity.
    module VmTimeParityIR
      module_function

      def imports
        [
          Function.new(id: 'vm_time_now', params: [], results: [:f64], import: ['tiny_host', 'time_now']),
          Function.new(id: 'vm_time_local_epoch', params: [:i32] * 6, results: [:f64], import: ['tiny_host', 'time_local_epoch']),
          Function.new(id: 'vm_time_local_offset', params: [:f64], results: [:i32], import: ['tiny_host', 'time_local_offset']),
          Function.new(id: 'vm_time_local_dst', params: [:f64], results: [:i32], import: ['tiny_host', 'time_local_dst'])
        ].freeze
      end

      # Instruction fragment for vm_send, whose fixed parameter/local indexes
      # match generic_runtime.wat. `selectors` captures scalar_arm trimming.
      def builtin_nodes(symbol_ids:, time_class:, type_error_class:, argument_error_class:, selectors: nil)
        selected = selectors && selectors.to_set
        arms = []
        add = lambda do |selector, arity, result_expression|
          next if selected && !selected.include?(selector)
          symbol = symbol_ids.fetch(selector)
          condition = [
            local(8), c32(11), ins(:i32_eq),
            *load32(local(7), 32), c32(time_class), ins(:i32_eq), ins(:i32_and),
            local(1), c32(symbol), ins(:i32_eq), ins(:i32_and)
          ]
          body = []
          if arity
            body.concat([local(3), c32(arity), ins(:i32_ne),
              Instruction.new(:if, bodies: [[c32(1), c32(argument_error_class), call('vm_error'), c64(0), ins(:return)]], results: [])])
          end
          body.concat(result_expression.call)
          arms.concat(condition)
          arms << Instruction.new(:if, bodies: [body], results: [])
        end

        add.call('__clock_millis', 0, -> { [c32(0), call('vm_time_now'), call('vm_box_float'), c64(0), ins(:return)] })
        add.call('__local_epoch', 6, lambda {
          args = 6.times.flat_map do |n|
            [*load64(local(2), n * 8), c64(3), ins(:i64_shr_s), ins(:i32_wrap_i64)]
          end
          [c32(0), *args, call('vm_time_local_epoch'), call('vm_box_float'), c64(0), ins(:return)]
        })
        %w[offset dst].each do |part|
          add.call("__local_#{part}", 1, lambda {
            [c32(0), *load64(local(2)), call('vm_number'), call("vm_time_local_#{part}"),
              ins(:i64_extend_i32_s), c64(3), ins(:i64_shl), c64(1), ins(:i64_or),
              c64(0), ins(:return)]
          })
        end
        arms.freeze
      end

      def local(index) = Instruction.new(:local_get, arguments: [index])
      def c32(value) = Instruction.new(:i32_const, arguments: [value])
      def c64(value) = Instruction.new(:i64_const, arguments: [value])
      def call(id) = Instruction.new(:call, arguments: [Ref.new(:function, id)])
      def ins(op) = Instruction.new(op)
      def load32(address, offset = 0) = [address, Instruction.new(:i32_load, arguments: [Ref.new(:memory, 'linear_memory'), offset, 4])]
      def load64(address, offset = 0) = [address, Instruction.new(:i64_load, arguments: [Ref.new(:memory, 'linear_memory'), offset, 8])]
    end

    # Prepared prepend module for the new folded builtin hook. Kept separate
    # from VmTimeParity so the pinned WAT emitter remains untouched.
    module VmTimeParityTypedBuiltins
      SELECTORS = %w[__clock_millis __local_epoch __local_offset __local_dst].freeze
      LOCAL_NAMES = {0=>'self',1=>'name',2=>'argv',3=>'argc',4=>'parent',5=>'block',6=>'id',7=>'p',8=>'kind',9=>'init_value',10=>'v',11=>'s',12=>'t'}.freeze

      def builtins_ir
        base = super
        return base unless cid('Time') > 0
        names = SELECTORS.select { |name| @symbol_ids.key?(name) }
        selected = @trim && !@dynamic_names ? (@required_builtins & names) : nil
        fragment = VmTimeParityIR.builtin_nodes(symbol_ids:@symbol_ids, time_class:cid('Time'),
          type_error_class:type_error_class, argument_error_class:argument_error_class, selectors:selected)
        NativeInstructionTreeAdapter.sequence(fragment, locals:LOCAL_NAMES) + base
      end
    end
  end
end
