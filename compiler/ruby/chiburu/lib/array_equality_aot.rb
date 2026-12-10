# frozen_string_literal: true
require_relative 'native_collection_runtime_ir'; module ChiburuPrototype
  class WatGenerator
    alias_method :collection_facts_before_array_equality, :prepare_app_collection_facts!
    def prepare_app_collection_facts!
      collection_facts_before_array_equality
      next_key=(@app_collection_fact_keys.values+@instance_type_keys.values).min.to_i-1
      @app_receiver_contexts.each do |id,context|
        record=@ireps.fetch(id)
        instructions(record).each do |ins|
          next unless ins['op']=='EQ'
          context['object_ids'].each do |owner_id|
            owner=@object_by_id.fetch(owner_id)
            [ins['args'][0],ins['args'][0]+1].each do |register|
              app_receiver_candidates(record,register,ins['pc'],owner).each do |object|
                next unless object['kind']=='Array'
                key=['Array.slot',object['id'],'*']
                next if @app_collection_fact_keys.key?(key)
                @app_collection_fact_keys[key]=next_key;next_key-=1
              end
            end
          end
        end
      end
    end

    def native_array_equality_types?(left,right)
      [left,right].all?{|type|type && !type.atoms.empty? && type.atoms.all?{|atom|saved_array_kind?(atom)}}
    end

    def validate_native_array_equality!(state,a)
      world=@snapshot.fetch('aot_lookup_methods',@snapshot.fetch('methods'))
      raise Unsupported,'Array#==: saved equality overrides require ordinary Ruby dispatch' if world.keys.any?{|name|name.end_with?('#==')}
      raise Unsupported,'Array#==: both operands must be proven Arrays' unless native_array_equality_types?(state[a]&.first,state[a+1]&.first)
      ids=[state[a].first,state[a+1].first].flat_map{|type|type.atoms.flat_map{|atom|saved_object_ids(atom)}}.uniq
      ids.each do |oid|
        object=@object_by_id.fetch(oid)
        raise Unsupported,'Array#==: redefined comparison requires Ruby dispatch' if instance_method_lookup(object['class'] || 'Array','==')
        key=@app_collection_fact_keys[['Array.slot',oid,'*']]
        raise Unsupported,'Array#==: complete current element facts unavailable' unless key && state[key]
        types=state[key].first
        raise Unsupported,'Array#==: nested, floating or custom elements require Ruby comparison' unless types.atoms.all?{|atom|%i[integer bool nil symbol string].include?(atom) || atom.to_s.start_with?('saved_string_')}
      end
      %w[Integer String Symbol NilClass TrueClass FalseClass].each do |klass|
        raise Unsupported,"Array#==: redefined #{klass}#== requires Ruby dispatch" if @snapshot['classes'].key?(klass) && instance_method_lookup(klass,'==')
      end
      @native_array_equality_used=true
    end

    alias_method :hash_runtime_before_array_equality, :app_hash_runtime_wat
    def app_hash_runtime_wat
      hash_runtime_before_array_equality+(@native_array_equality_used ? ModuleIR::NativeCollectionRuntimeIR.write_template('array_equality_aot') : '')
    end
  end
end
