# frozen_string_literal: true
module ChiburuPrototype
 module RubyIR
  class InitializationVM
    def self.runtime_mutable(value,symbolize:false)
      case value
      when Hash then value.to_h { |k,v| [symbolize ? k.to_sym : k.dup,runtime_mutable(v,symbolize:symbolize)] }
      when Array then value.map { |v| runtime_mutable(v,symbolize:symbolize) }
      when String then value.dup
      else value
      end
    end
    # Serialized snapshot input is confined to this compatibility entry point.
    def self.restore(bytes,snapshot)
      restore_program(bytes,Program.from_runtime(snapshot))
    end
    def self.restore_program(bytes,program)
      raise ArgumentError,'RubyIR::Program required' unless program.instance_of?(Program)
      data=runtime_mutable(program.snapshot)
      vm=new(bytes)
      vm.runtime_state.edit(:restore) do
      raise Unsupported,'saved graph source digest mismatch' unless data['source_digest']==Digest::SHA256.hexdigest(bytes)
      original=RuntimeImport.copy(vm.rite.records)
      if data['core_records_roots']
        # Standard-library and generated method records are appended. The
        # original app instruction stream remains byte-for-byte identifiable.
        valid=data['ireps'].length>=original.length && original.each_with_index.all? do |record,index|
          restored=data['ireps'][index].dup
          restored['children']=restored.fetch('children').select{|id|id<original.length}
          # Initialization eval appends a separately compiled IREP as a child
          # of its live caller. Ignore only that appended edge when proving
          # the captured application instructions still match their RITE.
          restored['rlen']=record['rlen']
          restored==record
        end
        raise Unsupported,'saved graph application RITE mismatch' unless valid
        vm.rite.records.replace(runtime_mutable(data.fetch('ireps'),symbolize:true))
      else
        raise Unsupported,'saved graph RITE mismatch' unless data['ireps']==original
      end
      ClosureSnapshot.new(data)
      vm.instance_variable_set(:@heap,data.fetch('objects').to_h{|o|[o.fetch('id'),o]})
      vm.instance_variable_set(:@next_id,data.fetch('objects').map{|o|o.fetch('id')}.max+1)
      main_id=data['main_object_id']
      vm.instance_variable_set(:@main_object,main_id ? {'ref'=>main_id} : nil)
      constants=data.fetch('scalar_constants',{})
      raise Unsupported,'invalid captured scalar constants' unless constants.is_a?(Hash) && constants.all?{|name,value|name.is_a?(String) && !data.fetch('classes').key?(name) && (value.nil? || value.equal?(true) || value.equal?(false))}
      vm.instance_variable_set(:@scalar_constants,constants)
      vm.instance_variable_set(:@classes,data.fetch('classes'))
      vm.instance_variable_set(:@methods,data.fetch('core_methods',{}).merge(data.fetch('methods')))
      vm.instance_variable_set(:@installed_core_methods,data.fetch('core_methods',{}))
      vm.instance_variable_set(:@installed_core_roots,data['core_records_roots'])
      vm.instance_variable_set(:@global_variables,data.fetch('global_variables',{}))
      vm.instance_variable_set(:@method_native_aliases,data.fetch('method_native_aliases',{}))
      vm.instance_variable_set(:@method_closures,data.fetch('method_closures',{}))
      vm.instance_variable_set(:@method_definition_names,data.fetch('method_definition_names',{}))
      vm.instance_variable_set(:@method_definition_tokens,data.fetch('method_definition_tokens',{}))
      vm.instance_variable_set(:@method_ruby2_keywords,data.fetch('method_ruby2_keywords',{}))
      vm.instance_variable_set(:@irep_ruby2_keywords,data.fetch('irep_ruby2_keywords',{}).to_h{|id,value|[Integer(id),value]})
      vm.instance_variable_set(:@next_method_definition_token,Array(data.fetch('method_definition_tokens',{}).values).select{|token|token.is_a?(Integer)}.max || 0)
      vm.instance_variable_set(:@record_owners,data.fetch('irep_owners',{}).transform_keys(&:to_i))
      vm.instance_variable_set(:@record_nesting,data.fetch('irep_nesting',{}).transform_keys(&:to_i))
      vm.instance_variable_set(:@class_values,data.fetch('objects').select{|object|object['kind']=='ClassRef'}.to_h{|object|[object['name'],{'ref'=>object['id']}]})
      vm.instance_variable_set(:@method_visibility,data.fetch('method_visibility',{}))
      vm.instance_variable_set(:@visibility_profile,data.key?('method_visibility'))
      vm.restore_defined_query_sites(data['source_loader']) if vm.respond_to?(:restore_defined_query_sites, true)
      vm.instance_variable_set(:@root_app_id,data.fetch('root_app_id'))
      vm.instance_variable_set(:@intern_symbols,data.fetch('symbols',[]).to_h{|s|[s.fetch('name'),s.fetch('id')]})
      vm.instance_variable_set(:@object_graph_used,true)
      vm.instance_variable_set(:@closure_initialization,true)
      vm.instance_variable_set(:@closure_classes_registered,true) if data['closure_contract']
      vm
      end
    end
  end
 end
end
