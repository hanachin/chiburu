# frozen_string_literal: true
module ChiburuPrototype
  class GuestVM
    alias_method :snapshot_before_scalar_methods, :snapshot
    def snapshot
      @object_graph_used=true if @methods.keys.any?{|name| %w[Integer String NilClass Symbol].include?(name.split('#',2).first)}
      # Native inspection can be the only request operation on a plain saved
      # String/Array. It still needs the restorable graph codec.
      @object_graph_used=true if @rite.records.any? do |record|
        record[:instructions].any? do |ins|
          %w[SEND SEND0 SSEND SSEND0].include?(ins[:op]) && %w[inspect to_s].include?(record[:symbols][ins[:args][1]])
        end
      end
      snapshot_before_scalar_methods
    end

    alias_method :initialize_before_arithmetic, :initialize
    def initialize(bytes)
      initialize_before_arithmetic(bytes)
      needed=@rite.records.any?{|record|record[:instructions].any?{|ins|ins[:op]=='DIV' || (%w[SEND SSEND].include?(ins[:op]) && record[:symbols][ins[:args][1]]=='/')} || record[:symbols].include?('ZeroDivisionError')}
      @object_graph_used=true if needed || @rite.records.any?{|record|record[:instructions].any?{|ins|%w[MUL LE GT GE].include?(ins[:op]) || (%w[SEND SSEND].include?(ins[:op]) && %w[* <= > >=].include?(record[:symbols][ins[:args][1]]))}}
      if needed
        @classes['Exception'] ||= {'id'=>69,'super'=>1,'builtin'=>true}
        @classes['StandardError'] ||= {'id'=>65,'super'=>@classes['Exception']['id'],'builtin'=>true}
        @classes['ZeroDivisionError']={'id'=>(@classes.values.map{|c|c['id']}+ClosureValues::CLASS_IDS.values).max+1,'super'=>@classes['StandardError']['id'],'builtin'=>true}
      end
    end
  end
end
