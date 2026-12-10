# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    HASH_MUTATORS=%w[clear delete __delete shift store default= default_proc= replace merge! update __merge compact! __compact rehash slice!].freeze
    def hash_api_validate!(record,ins,state)
      data=ins.fetch('hash_api');name=data['name'];a=ins['args'][0]
      if ins['keyword_merge']
        hash_api_arguments(record,ins).each{|argument|argument['object_ids'].each{|oid|app_keyword_error_key_domain!(oid)}}
        %w[String Symbol Integer NilClass TrueClass FalseClass].each do |klass|
          raise Unsupported,'keyword merging requires native key hash/eql? behavior' if %w[hash eql?].any?{|method|instance_method_lookup(klass,method)}
        end
      end
      scalar=lambda{|type|type && !type.atoms.empty? && type.atoms.all?{|atom|%i[integer bool nil symbol string].include?(atom) || atom.to_s.start_with?('saved_string_')}}
      if %w[replace merge merge! update __merge == eql? < <= > >=].include?(name)
        (1..data['argc']).each do |index|
          type=state[a+index]&.first
          raise Unsupported,"Hash##{name}: argument must be proven Hash; Ruby conversion/TypeError path remains unsupported" unless type && !type.atoms.empty? && type.atoms.all?{|atom|atom.to_s.start_with?('saved_hash_')}
        end
      end
      if %w[key? has_key? include? member? delete __delete store fetch assoc values_at fetch_values slice except __except slice!].include?(name)
        indexes=%w[store].include?(name) ? [1] : (name=='fetch' ? [1] : (1..data['argc']).to_a)
        indexes.each{|index|raise Unsupported,"Hash##{name}: custom key hash/eql? dispatch remains unsupported" unless scalar.call(state[a+index]&.first)}
      end
      if (name=='fetch' && data['argc']==1) || name=='fetch_values'
        hash_api_selected_selectors(record,ins).each do |selector|
          raise Unsupported,"Hash##{name}: dynamic missing-key inspection remains unsupported" unless selector
        end
      end
      if %w[value? has_value? key rassoc == eql? < <= > >=].include?(name)
        sources=[data]+(%w[== eql? < <= > >=].include?(name) ? hash_api_arguments(record,ins) : [])
        sources.each do |source|
          type=hash_api_value_types(source,state)
          raise Unsupported,"Hash##{name}: structural/custom value comparison remains unsupported" unless type.atoms.empty? || scalar.call(type)
        end
        if %w[value? has_value? key rassoc].include?(name)
          raise Unsupported,"Hash##{name}: custom value comparison remains unsupported" unless scalar.call(state[a+1]&.first)
        end
        %w[Integer String NilClass TrueClass FalseClass Symbol].each{|klass|raise Unsupported,"Hash##{name}: redefined #{klass}#== requires ordinary SEND dispatch" if @snapshot['classes'].key?(klass) && instance_method_lookup(klass,'==')}
      end
      if %w[default default_proc default_proc= values_at shift].include?(name)
        raise Unsupported,"Hash##{name}: default Proc callback remains unsupported" if (name!='default' || data['argc']!=0) && hash_default_proc_objects(data).any?
        if name=='default_proc='
          raise Unsupported,'Hash#default_proc=: Proc validation/callback remains unsupported' unless state[a+1]&.first&.atoms==[:nil]
        end
      end
      if HASH_MUTATORS.include?(name)
        frozen=data['object_ids'].any? do |oid|
          @object_by_id.fetch(oid)['frozen'] || Array(@hash_api_sites&.values).any?{|site|site['name']=='freeze' && site['object_ids'].include?(oid)}
        end
        raise Unsupported,"Hash##{name}: FrozenError path remains unsupported" if frozen
      end
    end
  end
end
