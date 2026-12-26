# frozen_string_literal: true
require_relative 'initialization_image'
require_relative 'append_plan'

module ChiburuPrototype
  module RubyIR
    # A capture and its edits have distinct snapshots, but only the prepared
    # one needs instruction indexes and dependency hashes. Never expose a
    # mutable graph to analysis or let a later edit affect an earlier view.
    class ProgramDraft
      attr_reader :snapshot

      def initialize(fields)
        @snapshot = RuntimeImport.copy(fields)
      end

      def update(fields)
        return if fields.empty?
        changes = RuntimeImport.copy(fields)
        raise Invalid, 'use append for IREP changes' if changes.key?('ireps')
        replace(changes)
      end

      def append(additions, roots, source)
        records = @snapshot.fetch('ireps')
        unless !records.empty? && records.each_with_index.all? { |record, i| record.fetch('id') == i }
          raise Invalid, 'function append requires contiguous IREP IDs beginning at zero'
        end
        plan = AppendPlan.new(next_id: records.size, additions: additions, roots: roots,
                              parent: records.fetch(0), update_rlen: true)
        changes = {'source_loader'=>RubyIR.copy(source)}
        unless additions.empty?
          changed = records.dup
          changed[0] = RubyIR.copy(plan.published_parent)
          changed.concat(RubyIR.copy(additions))
          changes['ireps'] = changed.freeze
        end
        replace(changes)
      end

      def publish
        @program ||= Program.allocate.tap { |program| program.send(:initialize_owned, @snapshot) }
      end

      # The static compiler reads the immutable snapshot directly. Check the
      # same graph without indexing or hashing every instruction for Ruby.
      def validated_snapshot
        records = @snapshot.fetch('ireps')
        ids = {}
        records.each do |record|
          id = Function.checked_id(record)
          Function.check_order(id, record.fetch('instructions')) { |row| Instruction.checked_pc(row) }
          raise Invalid, "duplicate irep/#{id}" if ids.key?(id)
          ids[id] = true
        end
        Program.check_children(records, ids)
        @snapshot
      end

      private

      def replace(changes)
        raise Invalid, 'draft already published' if @program
        @snapshot = @snapshot.merge(changes).freeze
      end
    end
  end
end
