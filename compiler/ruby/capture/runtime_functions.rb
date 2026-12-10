# frozen_string_literal: true
require_relative 'append_plan'
module ChiburuPrototype
  module RubyIR
    # Mutable initialization IR over the actual executor table. This is not an
    # immutable Program and does not publish analysis facts during execution.
    # Method cloning/composition and VM state still bypass this API; changes is NOT a
    # complete invalidation log until those producers and heap state migrate.
    class RuntimeFunctions
      attr_reader :records, :changes
      def initialize(records)
        @records, @changes = records, []
      end
      # Preserve the instruction Hash held by the active interpreter frame.
      def rewrite_instruction(record_id, pc, fields)
        instruction=records.fetch(record_id).fetch(:instructions).find { |entry| entry[:pc]==pc }
        raise Invalid, 'runtime instruction PC is missing' unless instruction
        raise Invalid, 'runtime rewrite cannot change PC' if fields.key?(:pc) && fields[:pc]!=pc
        instruction.merge!(fields)
        @changes << {'kind'=>'instruction', 'record_id'=>record_id, 'pc'=>pc}.freeze
        instruction
      end
      # Consume a newly parsed, private compilation unit. On any outcome the
      # caller relinquishes it. No clone of the RITE instruction graph is needed.
      def append_owned(unit, parent_id:, update_rlen:)
        offset = records.length
        unless offset > 0 && records.each_with_index.all? { |record, index| record.fetch(:id) == index }
          raise Invalid, 'runtime IREP IDs must be contiguous'
        end
        parent = records.fetch(parent_id)
        raise Invalid, 'empty compilation unit' if unit.empty?
        unit.each_with_index do |record, index|
          raise Invalid, 'compilation unit aliases executor records' if record.equal?(records[index])
          raise Invalid, 'compilation unit IDs must start at zero' unless record.fetch(:id) == index
          unless record.fetch(:children, []).all? { |id| id.is_a?(Integer) && id >= 0 && id < unit.length }
            raise Invalid, 'compilation unit has an external child reference'
          end
        end
        unit.each do |record|
          record[:id] += offset
          record[:children] = record.fetch(:children, []).map { |id| id + offset }
          yield record if block_given?
        end
        plan = AppendPlan.new(next_id: offset, additions: unit, roots: [offset], parent: parent,
          update_rlen: update_rlen, symbol_keys: true)
        # All structural validation precedes publication. Guest execution starts
        # AFTER this point; its exceptions retain this append and Ruby effects.
        plan.update_parent!
        records.concat(unit)
        @changes << { 'parent_id'=>parent_id, 'first_id'=>offset, 'count'=>unit.length,
          'update_rlen'=>update_rlen }.freeze
        offset
      end
    end
  end
end
