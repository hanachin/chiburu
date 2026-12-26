# frozen_string_literal: true

module ChiburuPrototype
  module RubyIR
    # Admission learns which fields to inspect and which representations to
    # try. These are requests for analysis, never claims about runtime values.
    class LoadDependencies
      def initialize(previous, current)
        @previous, @current = previous, current
        @before, @after = [previous, current].map { |image| image.fetch('program').snapshot }
      end

      def transfer(discovery)
        calls = discovery.fetch('calls', [])
        invalid = changed_records(calls)
        limit = @previous.fetch('source_count')
        stale = ->(id) { id >= limit || invalid.include?(id) }
        calls = calls.reject { |a, b| stale.call(a) || stale.call(b) }
        retain = ->(rows) { rows.reject { |id, _| stale.call(id.to_i) } }
        fields = discovery.fetch('fields').transform_values(&retain)
        arrays = translate_arrays(discovery.fetch('arrays'))
        boundaries = discovery.fetch('boundaries').reject(&stale)
        result = {'calls'=>calls, 'fields'=>fields, 'arrays'=>arrays, 'boundaries'=>boundaries}
        result['environment'] = retain.call(discovery['environment']) if discovery.key?('environment')
        if discovery.key?('nested_arrays')
          result['nested_arrays'] = discovery['nested_arrays'] && !boundaries.empty? &&
            arrays.size == discovery['arrays'].size
        end
        result
      end

      private

      # Linking can renumber every object after a newly reached class.
      # A Box token survives a relink, but the array itself can be mutated.
      def translate_arrays(ids)
        return [] if ids.empty?
        prior = @previous.fetch('references').invert
        ids.filter_map do |id|
          token = prior[{'ref'=>id}]
          next unless token
          old = @previous.fetch('arrays')[token]
          next unless old && old == @current.fetch('arrays')[token]
          @current.fetch('references').dig(token, 'ref')
        end
      end

      # Original source IDs are stable. Core, generated and eval IDs can
      # move. Recompute all such paths. A relocated core body by itself
      # does not change callers of the same builtin.
      def changed_records(calls)
        limit = @previous.fetch('source_count')
        changed = Set.new
        callers = Hash.new { |h,k| h[k] = [] }
        calls.each do |caller,callee|
          callers[callee] << caller if callee < limit
        end
        @before.fetch('ireps').each do |record|
          id = record.fetch('id')
          next if id >= limit
          if record != @after['ireps'][id] || @before['irep_nesting'][id.to_s] != @after['irep_nesting'][id.to_s]
            changed << id
          end
          record.fetch('children').each { |child| callers[child] << id }
        end
        @before.fetch('methods').each do |entry,id|
          next if id >= limit
          if @after['methods'][entry] != id || @after['method_visibility'][entry] != @before['method_visibility'][entry]
            changed << id
          end
        end
        queue = changed.to_a
        until queue.empty?
          callers[queue.pop].each { |caller| queue << caller if changed.add?(caller) }
        end
        changed
      end
    end
  end
end
