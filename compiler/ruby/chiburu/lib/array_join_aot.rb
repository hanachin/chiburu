# frozen_string_literal: true
require_relative 'native_collection_runtime_ir'; module ChiburuPrototype
  class WatGenerator
    alias_method :collection_facts_before_join, :prepare_app_collection_facts!
    def prepare_app_collection_facts!
      collection_facts_before_join
      return unless @ireps.any?{|record|record['symbols'].include?('join')}
      key=(@app_collection_fact_keys.values+@instance_type_keys.values).min.to_i-1
      @object_by_id.each_value do |object|
        next unless object['kind']=='Array'
        location=['Array.slot',object['id'],'*']
        next if @app_collection_fact_keys.key?(location)
        @app_collection_fact_keys[location]=key;key-=1
      end
    end
    alias_method :prune_before_scalar_join, :prune_runtime
    def prune_runtime(wat)
      wat=prune_before_scalar_join(wat)
      return wat unless @scalar_array_join
      # Convert into a fresh temporary array: never alter the caller's elements.
      wat=wat.gsub('(func $web_array_join ', '(func $web_string_array_join ')
      replacement=ModuleIR::NativeCollectionRuntimeIR.write_function(ModuleIR::NativeCollectionRuntimeIR.array_scalar_join_wrapper)
      app_replace_wat_function(wat,'web_array_join',replacement)















    end
  end
end
