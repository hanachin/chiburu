# frozen_string_literal: true
require_relative 'module_ir'

module ChiburuPrototype
  module ModuleIR
    # Semantic dispatch node. Selection, alias resolution and table layout are
    # independent of WAT. The lowerer uses the same node for structured Wasm IR.
    class DirectDispatch
      PARAMS = %i[i32 i64 i32 i32 i64 i32 i32].freeze
      RESULTS = %i[i32 i64 i64].freeze
      MESSAGE = 'unknown IREP id in full direct backend'.freeze
      attr_reader :targets, :table, :message_address, :exception_class

      def initialize(ids:, aliases:, table:, message_address:, exception_class:)
        raise Invalid, 'invalid IREP dispatch IDs' unless ids.all? { |id| id.is_a?(Integer) && (0...2**31).cover?(id) } && ids.uniq == ids
        raise Invalid, 'invalid dispatch table flag' unless [true, false].include?(table)
        @targets = ids.sort.to_h do |id|
          target = aliases.fetch(id, id)
          # A physical shared body can have an ID outside the logical domain.
          # The final Program validates that its function definition exists.
          raise Invalid, 'invalid dispatch alias target' unless target.is_a?(Integer) && (0...2**31).cover?(target)
          [id, Ref.new(:function, "vm_aot_#{target}")]
        end.freeze
        raise Invalid, 'invalid dispatch message address' unless message_address.is_a?(Integer) && (0...2**32).cover?(message_address)
        raise Invalid, 'invalid dispatch exception class' unless exception_class.is_a?(Integer) && (0...2**31).cover?(exception_class)
        @table, @message_address, @exception_class = table, message_address, exception_class
        freeze
      end
      def minimum = targets.keys.first || 0
      def maximum = targets.keys.last || -1
      def span = maximum - minimum + 1
      def slots
        (minimum..maximum).map { |id| targets.fetch(id) { Ref.new(:function, 'vm_aot_unknown') } }.freeze
      end
      def holes = span - targets.size
      def instruction(op, *arguments, **options) = Instruction.new(op, arguments: arguments, **options)
      def arguments = PARAMS.each_index.map { |i| instruction(:local_get, i) }
      def unknown_result
        [instruction(:i32_const, 1), instruction(:i32_const, exception_class),
         instruction(:i32_const, message_address), instruction(:i32_const, MESSAGE.bytesize),
         instruction(:call, Ref.new(:function, 'string_copy')), instruction(:i32_const, 1),
         instruction(:i64_const, 0), instruction(:i64_const, 0),
         instruction(:call, Ref.new(:function, 'vm_exception_new')), instruction(:i64_const, 0)]
      end
      def function(id: 'vm_exec')
        body = if table
          index = [instruction(:local_get, 0), instruction(:i32_const, minimum), instruction(:i32_sub)]
          index + [instruction(:i32_const, span), instruction(:i32_ge_u),
            instruction(:if, bodies: [unknown_result + [instruction(:return)]])] +
            arguments + index + [instruction(:call_indirect, Ref.new(:type, 'vm_aot_type'), Ref.new(:table, 'vm_aot_table')), instruction(:return)]
        else
          targets.flat_map do |logical, target|
            [instruction(:local_get, 0), instruction(:i32_const, logical), instruction(:i32_eq),
             instruction(:if, bodies: [arguments + [instruction(:call, target), instruction(:return)]])]
          end + unknown_result + [instruction(:return)]
        end
        Function.new(id: id, params: PARAMS, results: RESULTS, body: body)
      end
      def table_definitions(maximum: span)
        return [] unless table
        definitions = [FunctionType.new(id: 'vm_aot_type', params: PARAMS, results: RESULTS),
          Table.new(id: 'vm_aot_table', minimum: span, maximum: maximum, elements: slots)]
        definitions << Function.new(id: 'vm_aot_unknown', params: PARAMS, results: RESULTS,
          body: unknown_result + [instruction(:return)]) if holes.positive?
        definitions.freeze
      end
      def manifest
        names = slots.map { |ref| "$#{ref.id}" }
        {'enabled'=>true,'callers'=>['vm_exec_object_body'],'indirect_aot_callsite_count'=>1,
         'logical_id_slots'=>targets.size,'minimum_irep_id'=>minimum,'maximum_irep_id'=>maximum,
         'table_slot_count'=>span,'hole_count'=>holes,'slot_targets'=>names,
         'slot_targets_sha256'=>Digest::SHA256.hexdigest(JSON.generate(names)),
         'logical_ids_map_to_exact_aot_aliases'=>true,'original_id_passed_to_aot_body'=>true,
         'negative_and_out_of_range_ids_return_not_implemented_error'=>true}
      end
    end
  end
end
