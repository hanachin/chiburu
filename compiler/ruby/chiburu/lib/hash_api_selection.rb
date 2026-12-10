# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    def hash_api_selected_selectors(record,ins)
      (1..ins['hash_api']['argc']).map{|index|hash_api_selector(record,ins['args'][0]+index,ins['pc'])}
    end
    def hash_api_selection_fact(record,ins,selector,source,default)
      name=ins['hash_api']['name'];selected=hash_api_selected_selectors(record,ins)
      return default if name=='clear' && selector!='*'
      return HeapFact.new(type:'',literals:[],points_to:[],versions:['empty-hash']) if name=='clear' && selector=='*'
      return source if selector=='*'
      if %w[slice slice!].include?(name)
        return default if selected.none?(&:nil?) && !selected.include?(selector)
        return source.join(default) if selected.any?(&:nil?)
      elsif %w[except __except].include?(name)
        return default if selected.include?(selector)
        return source.join(default) if selected.any?(&:nil?)
      elsif %w[compact compact! __compact].include?(name)
        atoms=source.type.split('|');trimmed=HeapFact.new(type:TypeSet.new(atoms-['nil']).to_s,literals:source.literals.compact,points_to:source.points_to,versions:source.versions)
        return atoms.include?('nil') ? trimmed.join(default) : trimmed
      end
      source
    end
    alias_method :selection_types_before_hash_api, :hash_api_transfer_types!
    def hash_api_transfer_types!(record,ins,before,state)
      selection_types_before_hash_api(record,ins,before,state)
      data=ins['hash_api'];name=data['name'];return unless %w[clear slice slice! except __except compact compact! __compact replace].include?(name)
      site=ins['app_collection_site'];targets=site && site['kind']=='Hash' ? [site['site_id']] : data['object_ids']
      source=name=='replace' ? hash_api_arguments(record,ins).first : data
      default=%w[slice slice!].include?(name) ? TypeSet.new([:nil]) : source['object_ids'].filter_map{|oid|before[@app_collection_fact_keys[['Hash.default',oid,'value']]]&.first}.reduce(TypeSet.new([])){|l,r|l.union(r)}
      @app_collection_fact_keys.each do |(kind,oid,selector),key|
        next unless targets.include?(oid)
        if kind=='Hash.default';state[key]=[default,"hash-selection-default:#{ins['pc']}"];next;end
        next unless kind=='Hash.entry'
        types=hash_api_value_types(source,before,selector)
        fact=hash_api_selection_fact(record,ins,selector,HeapFact.new(type:types.to_s,literals:[],points_to:[],versions:[]),HeapFact.new(type:default.to_s,literals:[],points_to:[],versions:[]))
        state[key]=[TypeSet.new(fact.type.split('|')),"hash-selection:#{ins['pc']}"]
      end
    end
    alias_method :selection_heap_before_hash_api, :app_collection_created!
    def app_collection_created!(record,ins,operation,state,symbolic,capture_before)
      original=state.dup
      selection_heap_before_hash_api(record,ins,operation,state,symbolic,capture_before)
      data=ins['hash_api'];return unless data && %w[clear slice slice! except __except compact compact! __compact replace].include?(data['name'])
      site=ins['app_collection_site'];targets=site && site['kind']=='Hash' ? [site['site_id']] : data['object_ids']
      source=data['name']=='replace' ? hash_api_arguments(record,ins).first : data
      default=%w[slice slice!].include?(data['name']) ? heap_fact_for_snapshot_value(nil) : hash_api_fact(source,original,'value','Hash.default')
      @app_collection_fact_keys.each_key do |kind,oid,selector|
        next unless targets.include?(oid) && %w[Hash.entry Hash.default].include?(kind)
        fact=kind=='Hash.default' ? default : hash_api_selection_fact(record,ins,selector,hash_api_fact(source,original,selector),default)
        loc=[kind,oid,selector];state[loc]=fact;symbolic[loc]=[{'source_pc'=>ins['pc'],'fact'=>fact}]
      end
    end
  end
end
