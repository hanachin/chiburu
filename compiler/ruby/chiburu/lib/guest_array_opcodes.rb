# frozen_string_literal: true
module ChiburuPrototype
  class GuestVM
    alias_method :snapshot_before_array_opcodes, :snapshot
    def snapshot
      # The collection backend uses graph identities even for a plain App
      # holding only an Array. No unrelated instance is needed to enable it.
      @object_graph_used=true if @methods.keys.any?{|method|%w[Array Object].include?(method.split('#',2).first) && %w[[] []= << push].include?(method.split('#',2).last)}
      @object_graph_used=true if @rite.records.any? do |record|
        record[:instructions].any? do |ins|
          %w[ARYCAT ARYPUSH ARYSPLAT AREF ASET APOST SETIDX].include?(ins[:op]) ||
            (%w[SEND SEND0].include?(ins[:op]) && %w[[]= << push].include?(record[:symbols][ins[:args][1]]))
        end
      end
      snapshot_before_array_opcodes
    end
  end
end
