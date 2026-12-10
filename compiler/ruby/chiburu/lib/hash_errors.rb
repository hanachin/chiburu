# frozen_string_literal: true
module ChiburuPrototype
  class GuestVM
    alias_method :initialize_before_hash_errors, :initialize
    def initialize(bytes)
      initialize_before_hash_errors(bytes)
      if @rite.records.any?{|r|(r[:symbols] & %w[fetch fetch_values KeyError]).any?}
        closure_class_contract!
        @classes['KeyError']={'id'=>(@classes.values.map{|c|c['id']}+ClosureValues::CLASS_IDS.values).max+1,'super'=>@classes.fetch('StandardError')['id'],'builtin'=>true}
      end
    end
  end
end
