# frozen_string_literal: true
require_relative 'append_plan'
module ChiburuPrototype
  module RubyIR
    # Relocate a newly compiled unit into the core record table.
    class RuntimeFunctions
      attr_reader :records

      def initialize(records)
        @records = records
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
        plan.update_parent!
        records.concat(unit)
        offset
      end
    end
  end
end
