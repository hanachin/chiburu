# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    def hash_default_proc_source_ids(data, seen=Set.new)
      data['object_ids'].flat_map do |oid|
        next [] if seen.include?(oid)
        seen=seen.dup.add(oid)
        object=@object_by_id.fetch(oid)
        site=object['allocation_site'] && @app_collection_allocation_sites[object['allocation_site']]
        source=site && site['hash_api']
        inherited=source && %w[dup clone compact except __except merge].include?(source['name'])
        sources=inherited ? hash_default_proc_source_ids(source,seen) : []
        Array(@hash_api_sites&.to_a).each do |(id,pc),operation|
          next unless operation['name']=='replace' && operation['object_ids'].include?(oid)
          record=@ireps.fetch(id);ins=instructions(record).find{|item|item['pc']==pc}
          raise Unsupported,'Hash#replace default Proc source is uncomputed' unless ins
          copy=ins.merge('hash_api'=>operation)
          hash_api_arguments(record,copy).each{|argument|sources.concat(hash_default_proc_source_ids(argument,seen))}
        end
        [oid]+sources
      end.uniq
    end
    def hash_default_proc_objects(data)
      hash_default_proc_source_ids(data).filter_map do |oid|
        value=@object_by_id.fetch(oid)['default_proc'];@object_by_id[value['ref']] if value
      end.uniq{|o|o['id']}
    end
    def hash_collection_default_proc_validate!(ins,state)
      data=ins['collection_operation'];return unless data['kind']=='Hash.entry'
      return if ins['hash_default_present_branch']
      return if hash_default_proc_objects(data).empty?
      present=data['object_ids'].all? do |oid|
        key=@app_collection_fact_keys[['Hash.presence',oid,data['selector']]]
        state && state[key]&.first&.atoms==[:hash_present]
      end
      raise Unsupported,'Hash#[]: possible missing-key default Proc requires callback lowering' unless present
    end
    alias_method :proc_definition_before_hash_default_value, :proc_closure_from_definition
    def proc_closure_from_definition(record,register,pc,context=nil,seen=Set.new)
      definition,=trace_move_def(instructions(record),register,pc)
      data=definition && (definition['hash_api'] || @hash_api_sites&.[]([record['id'],definition['pc']]))
      if data && data['name']=='default_proc'
        closures=hash_default_proc_objects(data);return closures.first if closures.one?
      end
      proc_definition_before_hash_default_value(record,register,pc,context,seen)
    end
    alias_method :result_before_hash_default_value, :hash_api_result_type
    def hash_api_result_type(record,ins,state)
      data=ins['hash_api']
      if data['name']=='default_proc'
        closures=hash_default_proc_objects(data)
        types=closures.map{|closure|"saved_proc_#{closure['id']}"}
        types<<:nil if data['object_ids'].any?{|oid|hash_default_proc_objects({'object_ids'=>[oid]}).empty?}
        return TypeSet.new(types)
      end
      result_before_hash_default_value(record,ins,state)
    end
    alias_method :validate_before_hash_default_value, :hash_api_validate!
    def hash_api_validate!(record,ins,state)
      data=ins['hash_api']
      if data['name']=='default_proc' && hash_default_proc_objects(data).any?
        mutated=Array(@hash_api_sites&.values).any?{|site|%w[default= default_proc= replace].include?(site['name']) && (site['object_ids'] & hash_default_proc_source_ids(data)).any?}
        raise Unsupported,'Hash#default_proc: mutable Proc state requires current closure identity facts' if mutated
        return require_native_hash_dependencies!('default_proc',[])
      end
      validate_before_hash_default_value(record,ins,state)
    end
  end
end
