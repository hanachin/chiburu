# frozen_string_literal: true
require 'json'
require_relative 'runtime_functions'
module ChiburuPrototype
  module RubyIR
    # A synchronous, private edit for legacy string-key builders. Materialize
    # only fetched records; publish only those records and new functions.
    # This is not a complete VM mutation tracker or a concurrent transaction.
    class RuntimeEdit
      def initialize(runtime)
        @runtime = runtime
        @size = runtime.records.length
        @existing = {}
        @added = []
        @committed = false
      end
      def length; @size + @added.length; end
      def fetch(id)
        raise Invalid, 'edit already committed' if @committed
        raise IndexError, 'invalid runtime function ID' unless id.is_a?(Integer) && id >= 0 && id < length
        return @added.fetch(id - @size) if id >= @size
        @existing[id] ||= JSON.parse(JSON.generate(@runtime.records.fetch(id)))
      end
      def <<(record)
        raise Invalid, 'edit already committed' if @committed
        raise Invalid, 'noncontiguous runtime edit append' unless record.fetch('id') == length
        @added << record
        self
      end
      def commit!
        raise Invalid, 'edit already committed' if @committed
        raise Invalid, 'runtime table changed during edit' unless @runtime.records.length == @size
        updates = @existing.map { |id, record| [id, convert(record, id)] }
        additions = @added.each_with_index.map { |record, i| convert(record, @size + i) }
        # Conversion and validation finish before touching live records. Preserve
        # existing record Hash identity because active VM frames reference it.
        updates.each { |id, record| @runtime.records.fetch(id).replace(record) }
        @runtime.records.concat(additions)
        @runtime.changes << {'kind'=>'edit', 'updated_ids'=>updates.map(&:first).freeze,
          'first_id'=>@size, 'count'=>additions.length}.freeze
        @committed = true
        self
      end
      private
      def convert(record, id)
        raise Invalid, 'runtime edit changes function ID' unless record.fetch('id') == id
        unless record.fetch('children').all? { |child| child.is_a?(Integer) && child >= 0 && child < length }
          raise Invalid, 'runtime edit has missing child'
        end
        JSON.parse(JSON.generate(record), symbolize_names: true)
      end
    end
  end
end
