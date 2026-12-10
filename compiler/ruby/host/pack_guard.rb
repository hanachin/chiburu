# frozen_string_literal: true
require_relative '../capture/pack_preparation'
module ChiburuWIT
  # The legacy format specializer can replace a method with a childless IREP
  # while leaving its former children in the catalog. Decline that optimization;
  # do not reparent records, delete them, or relax lexical-graph validation.
  module PackGuard
    def apply(snapshot)
      candidate=super
      return candidate if candidate.equal?(snapshot)
      old=snapshot.fetch('ireps')
      preserved=candidate.fetch('ireps').each_with_index.all? do |record,id|
        (old.fetch(id).fetch('children')-record.fetch('children')).empty?
      end
      preserved ? candidate : snapshot
    end
  end
end
ChiburuPrototype::RubyIR::PackPreparation.singleton_class.prepend(ChiburuWIT::PackGuard)
