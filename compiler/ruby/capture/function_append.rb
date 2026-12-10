# frozen_string_literal: true
require_relative 'append_plan'

module ChiburuPrototype
  module RubyIR
    # Publication boundary for appended compilation units. The mutable VM's
    # execution/exception state is not a transaction and is not rolled back.
    # Ownership of changed records transfers by copy only at Program.revise.
    class FunctionAppend
      attr_reader :program, :next_id

      def initialize(program, parent_id: 0)
        raise ArgumentError, 'RubyIR::Program required' unless program.instance_of?(Program)
        records = program.snapshot.fetch('ireps')
        unless !records.empty? && records.each_with_index.all? { |record, index| record.fetch('id') == index }
          raise Invalid, 'function append requires contiguous IREP IDs beginning at zero'
        end
        @program, @next_id = program, records.length
        @parent = program.functions.fetch(parent_id).record
      end

      # install_core historically leaves rlen unchanged; imported source units
      # increment it. Require the producer to choose explicitly, preserving
      # both contracts until their VM consumers are migrated.
      def publish(additions:, roots:, update_rlen:, snapshot_changes: {})
        plan = AppendPlan.new(next_id: next_id, additions: additions, roots: roots,
          parent: @parent, update_rlen: update_rlen)
        return program.revise(snapshot_changes: snapshot_changes) if additions.empty?
        parent = plan.published_parent
        program.revise(replace_functions: [parent, *additions], snapshot_changes: snapshot_changes)
      end
    end
  end
end
