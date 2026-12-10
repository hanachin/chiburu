# frozen_string_literal: true
require_relative 'app_scalar_runtime'
module ChiburuPrototype
  class WatGenerator
    include AppScalarRuntime
    def prepare_app_scalar_operations!
      return unless @app_instance_profile
      @app_receiver_contexts.each_key do |id|
        record=@ireps.fetch(id)
        instructions(record).each do |ins|
          next unless %w[SEND SEND0].include?(ins['op']) && symbol(record,ins['args'][1])=='to_s' && (ins['op']=='SEND0' || ins['args'][2]==0)
          next if %w[Integer String NilClass Symbol].any?{|klass| @snapshot.fetch('classes').key?(klass) && instance_method_lookup(klass,'to_s')}
          ins['op']='APPTOSTRING'
          @app_scalar_requested=true
        end
      end
    end
    alias_method :prune_runtime_before_app_scalars, :prune_runtime
    def prune_runtime(wat)
      wat=prune_runtime_before_app_scalars(wat)
      wat.insert(wat.rindex(')'),app_scalar_runtime_wat) if @app_scalar_requested || wat.include?('(call $app_integer_to_s ')
      wat
    end
  end
end
