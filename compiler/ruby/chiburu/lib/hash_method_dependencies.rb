# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    alias_method :closed_lookup_before_hash_native_owners, :closed_instance_method_lookup
    def closed_instance_method_lookup(klass,method)
      if klass=='Hash' && (HASH_API_NAMES.include?(method) || HASH_BLOCK_MODES.key?(method) || %w[[] []=].include?(method))
        catalog=@snapshot.fetch('aot_lookup_methods',@snapshot.fetch('methods'))
        id=catalog["Hash##{method}"];return ['Hash',id] if id
        if method=='to_a' && (id=catalog['Enumerable#to_a'])
          return ['Enumerable',id]
        end
        return nil unless %w[freeze frozen? dup clone].include?(method)
      end
      closed_lookup_before_hash_native_owners(klass,method)
    end

    # The snapshot records Ruby definitions, while the sealed catalog owns
    # native/core Hash entries. An Object definition cannot shadow a Hash entry.
    alias_method :lookup_before_hash_native_owners, :instance_method_lookup
    def instance_method_lookup(klass,method)
      if klass=='Hash' && (HASH_API_NAMES.include?(method) || HASH_BLOCK_MODES.key?(method) || %w[[] []=].include?(method))
        id=@snapshot['methods']["Hash##{method}"];return ['Hash',id] if id
        if method=='to_a' && (id=@snapshot['methods']['Enumerable#to_a'])
          return ['Enumerable',id]
        end
        return nil unless %w[freeze frozen? dup clone].include?(method)
      end
      lookup_before_hash_native_owners(klass,method)
    end
    def require_native_hash_dependencies!(method,dependencies)
      dependencies.each do |klass,name|
        next unless @snapshot['classes'].key?(klass)
        raise Unsupported,"Hash##{method}: #{klass}##{name} was redefined; native expansion requires ordinary SEND composition" if instance_method_lookup(klass,name)
      end
    end
    alias_method :validate_before_hash_dependencies, :hash_api_validate!
    def hash_api_validate!(record,ins,state)
      validate_before_hash_dependencies(record,ins,state)
      name=ins['hash_api']['name']
      methods=case name
      when 'delete' then ['__delete']
      when 'merge' then ['dup','__merge']
      when 'merge!','update' then ['__merge']
      when 'compact' then ['dup','__compact']
      when 'compact!' then ['__compact']
      when 'fetch','fetch_values' then ['key?','[]']
      when 'invert','to_a' then ['each','keys','values','size','[]=']
      when '<','<=','>','>=' then ['each','keys','values','size','key?','[]']
      else []
      end
      require_native_hash_dependencies!(name,methods.map{|method|['Hash',method]})
      if hash_missing_key_site?(record,ins)
        require_native_hash_dependencies!(name,%w[String Integer Symbol NilClass TrueClass FalseClass].map{|klass|[klass,'inspect']})
      end
      if name=='eql?'
        require_native_hash_dependencies!(name,%w[String Integer Symbol NilClass TrueClass FalseClass].map{|klass|[klass,'eql?']})
      end
    end
    alias_method :emit_before_hash_dependencies, :emit_saved_proc_call
    def emit_saved_proc_call(record,ins,binding)
      data=ins['app_iteration']
      if data && data['kind']=='Hash.entry'
        mode=data['hash_mode'];name=data['name'];methods=case mode
        when 0 then %w[keys values size]
        when 1 then %w[keys]
        when 2 then %w[values]
        when 3,4 then %w[each keys values size []=]
        when 5,6,7,8 then %w[each keys values size delete __delete]
        when 9 then %w[keys [] []=]
        when 10 then %w[transform_keys keys [] []= replace]
        when 11,12 then %w[keys [] []=]
        else []
        end
        require_native_hash_dependencies!(name,methods.map{|method|['Hash',method]})
        require_native_hash_dependencies!(name,[['Array','each']]) if [1,2,9,10,11,12].include?(mode)
        if [5,6,7,8,10,12].include?(mode) && data['object_ids'].any?{|oid|@object_by_id.fetch(oid)['frozen'] || Array(@hash_api_sites&.values).any?{|site|site['name']=='freeze' && site['object_ids'].include?(oid)}}
          raise Unsupported,"Hash##{name}: frozen receiver error path remains unsupported"
        end
        if [9,10].include?(mode)
          type=hash_iteration_callback_fact(record,ins).type.split('|')
          raise Unsupported,"Hash##{name}: custom key hash/eql? dispatch remains unsupported" unless !type.empty? && (type-%w[string integer bool nil symbol]).empty?
        end
      end
      emit_before_hash_dependencies(record,ins,binding)
    end
  end
end
