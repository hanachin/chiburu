# frozen_string_literal: true
require_relative 'program'
module ChiburuPrototype
  module RubyIR
    # One append shape shared by immutable publication and the mutable
    # initialization executor. Key representation stays native at each boundary.
    class AppendPlan
      attr_reader :roots, :rlen
      def initialize(next_id:, additions:, roots:, parent:, update_rlen:, symbol_keys: false)
        @children_key, @rlen_key, id_key = symbol_keys ? [:children, :rlen, :id] : %w[children rlen id]
        unless update_rlen == true || update_rlen == false
          raise Invalid, 'update_rlen must be explicit true or false'
        end
        unless additions.each_with_index.all? { |record, index| record.fetch(id_key) == next_id + index }
          raise Invalid, 'appended IREP IDs must be contiguous and fresh'
        end
        limit = next_id + additions.length
        unless roots.uniq.length == roots.length && roots.all? { |id| id.is_a?(Integer) && id >= next_id && id < limit }
          raise Invalid, 'appended roots must be unique new IREP IDs'
        end
        raise Invalid, 'appended compilation units require roots' if additions.any? && roots.empty?
        @roots, @parent, @update_rlen = roots, parent, update_rlen
        @rlen = parent.fetch(@rlen_key, 0) + roots.length if update_rlen
        parent.fetch(@children_key)
      end
      def published_parent
        result = @parent.merge(@children_key => @parent.fetch(@children_key) + roots)
        result[@rlen_key] = rlen if @update_rlen
        result
      end
      def update_parent!
        @parent.fetch(@children_key).concat(roots)
        @parent[@rlen_key] = rlen if @update_rlen
      end
    end
  end
end
